// Copyright 2010-2021, Google Inc.
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//     * Redistributions of source code must retain the above copyright
// notice, this list of conditions and the following disclaimer.
//     * Redistributions in binary form must reproduce the above
// copyright notice, this list of conditions and the following disclaimer
// in the documentation and/or other materials provided with the
// distribution.
//     * Neither the name of Google Inc. nor the names of its
// contributors may be used to endorse or promote products derived from
// this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

#include "session/session.h"

#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iostream>
#include <iterator>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <tuple>
#include <utility>
#include <vector>

#include "absl/log/check.h"
#include "absl/log/log.h"
#include "absl/status/statusor.h"
#include "absl/strings/match.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/str_join.h"
#include "absl/strings/str_format.h"
#include "absl/strings/string_view.h"
#include "absl/time/clock.h"
#include "absl/time/time.h"
#include "absl/types/span.h"
#include "base/strings/assign.h"
#include "base/strings/unicode.h"
#include "base/system_util.h"
#include "base/util.h"
#include "base/vlog.h"
#include "composer/composer.h"
#include "composer/key_parser.h"
#include "composer/table.h"
#include "config/config_handler.h"
#include "converter/attribute.h"
#include "converter/candidate.h"
#include "converter/converter_mock.h"
#include "converter/segments.h"
#include "data_manager/testing/mock_data_manager.h"
#include "dictionary/dictionary_interface.h"
#include "dictionary/pos_matcher.h"
#include "engine/engine.h"
#include "engine/engine_converter.h"
#include "engine/engine_factory.h"
#include "engine/engine_mock.h"
#include "engine/mock_data_engine_factory.h"
#include "engine/modules.h"
#include "engine/zenz_rejection_store.h"
#include "prediction/user_history_storage.h"
#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "protocol/user_dictionary_storage.pb.h"
#include "request/conversion_request.h"
#include "request/request_test_util.h"
#include "rewriter/transliteration_rewriter.h"
#include "session/ime_context.h"
#include "session/keymap.h"
#include "session/zenz_output_validator.h"
#include "session/zenz_prompt_builder.h"
#include "testing/gmock.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"
#include "testing/test_peer.h"
#include "transliteration/transliteration.h"

namespace mozc {

namespace session {

class SessionTestPeer : testing::TestPeer<Session> {
 public:
  explicit SessionTestPeer(Session& session)
      : testing::TestPeer<Session>(session) {}

  PEER_METHOD(IsFullWidthInsertSpace);
  PEER_METHOD(MaybeUpdateCandidateActionFooter);
  PEER_METHOD(PushUndoContext);
  PEER_METHOD(MaybeScheduleZenzLiveCorrection);
  PEER_METHOD(ShowZenzLiveFix);
  PEER_METHOD(SetPendingDirectCommitLearningFromCommittedResult);
  PEER_METHOD(ConfirmPendingDirectCommitLearning);
  PEER_METHOD(DiscardPendingDirectCommitLearning);
  PEER_METHOD(HandlePendingDirectCommitLearningForKeyEvent);
  PEER_METHOD(HandlePendingDirectCommitLearningForSessionCommand);
  PEER_METHOD(Suggest);
  PEER_METHOD(MaybeStartLiveConversion);
  PEER_METHOD(OutputPendingLiveConversion);
  PEER_METHOD(BuildStablePresentationSpans);
  PEER_METHOD(MergeStablePresentationSpans);
  PEER_METHOD(AttachLiveConversionSuggestionCandidateWindow);
  PEER_METHOD(AttachCachedLiveConversionSuggestionCandidateWindow);
  PEER_METHOD(OutputCurrentLiveConversionWithZenzPending);

  PEER_VARIABLE(context_);
  PEER_VARIABLE(undo_contexts_);
  PEER_VARIABLE(live_conversion_active_);
  PEER_VARIABLE(live_conversion_key_);
  PEER_VARIABLE(live_conversion_preedit_);
  PEER_VARIABLE(live_conversion_value_);
  PEER_VARIABLE(live_conversion_preedit_output_);
  PEER_VARIABLE(pending_live_conversion_presentation_);
  PEER_VARIABLE(live_conversion_suggestion_candidate_window_);
  PEER_VARIABLE(live_conversion_suggestion_context_);
  PEER_VARIABLE(zenz_live_visible_generation_);
  PEER_VARIABLE(zenz_live_key_);
  PEER_VARIABLE(zenz_live_value_);
  PEER_VARIABLE(zenz_rejection_reverted_);
  PEER_VARIABLE(zenz_space_fix_);
  PEER_VARIABLE(zenz_reverted_changes_);
  PEER_VARIABLE(zenz_rejection_withheld_);
  PEER_VARIABLE(zenz_live_changes_);
  PEER_VARIABLE(held_live_conversion_display_);
  PEER_METHOD(ClearZenzLiveCorrectionState);
  PEER_METHOD(TakeZenzFixUnlessTurnedDown);
  PEER_METHOD(HasVisibleZenzLiveCorrection);
  PEER_VARIABLE(zenz_live_mozc_value_);
  PEER_VARIABLE(zenz_live_stable_spans_);
  PEER_VARIABLE(zenz_live_reading_corrections_);
  PEER_VARIABLE(zenz_live_corrector_);
  PEER_VARIABLE(pending_zenz_live_);
  PEER_VARIABLE(zenz_verify_unsupported_);
  PEER_VARIABLE(settled_zenz_check_output_);
  PEER_METHOD(SettleZenzCheck);
  PEER_METHOD(OutputSettledZenzCheckIfNone);
  PEER_VARIABLE(pending_direct_commit_learning_);
  PEER_VARIABLE(pending_reranked_preedit_commit_after_convert_cancel_);
  PEER_VARIABLE(pending_command_sequence_);
  PEER_VARIABLE(command_sequence_generation_);
  PEER_VARIABLE(pending_command_sequence_key_);
};

namespace {
using ::mozc::commands::Request;
using ::testing::_;
using ::testing::AtLeast;
using ::testing::Contains;
using ::testing::DoAll;
using ::testing::ElementsAre;
using ::testing::Invoke;
using ::testing::Mock;
using ::testing::Return;
using ::testing::SetArgPointee;

void SetSendKeyCommandWithKeyString(const absl::string_view key_string,
                                    commands::Command* command) {
  command->Clear();
  command->mutable_input()->set_type(commands::Input::SEND_KEY);
  commands::KeyEvent* key = command->mutable_input()->mutable_key();
  key->set_key_string(key_string);
}

bool SetSendKeyCommand(const absl::string_view key,
                       commands::Command* command) {
  command->Clear();
  command->mutable_input()->set_type(commands::Input::SEND_KEY);
  return KeyParser::ParseKey(key, command->mutable_input()->mutable_key());
}

bool SendKey(const absl::string_view key, Session* session,
             commands::Command* command) {
  if (!SetSendKeyCommand(key, command)) {
    return false;
  }
  return session->SendKey(command);
}

bool SendKeyWithMode(const absl::string_view key,
                     commands::CompositionMode mode, Session* session,
                     commands::Command* command) {
  if (!SetSendKeyCommand(key, command)) {
    return false;
  }
  command->mutable_input()->mutable_key()->set_mode(mode);
  return session->SendKey(command);
}

bool SendKeyWithModeAndActivated(const absl::string_view key, bool activated,
                                 commands::CompositionMode mode,
                                 Session* session, commands::Command* command) {
  if (!SetSendKeyCommand(key, command)) {
    return false;
  }
  command->mutable_input()->mutable_key()->set_activated(activated);
  command->mutable_input()->mutable_key()->set_mode(mode);
  return session->SendKey(command);
}

bool TestSendKey(const absl::string_view key, Session* session,
                 commands::Command* command) {
  if (!SetSendKeyCommand(key, command)) {
    return false;
  }
  return session->TestSendKey(command);
}

bool TestSendKeyWithMode(const absl::string_view key,
                         commands::CompositionMode mode, Session* session,
                         commands::Command* command) {
  if (!SetSendKeyCommand(key, command)) {
    return false;
  }
  command->mutable_input()->mutable_key()->set_mode(mode);
  return session->TestSendKey(command);
}

bool TestSendKeyWithModeAndActivated(const absl::string_view key,
                                     bool activated,
                                     commands::CompositionMode mode,
                                     Session* session,
                                     commands::Command* command) {
  if (!SetSendKeyCommand(key, command)) {
    return false;
  }
  command->mutable_input()->mutable_key()->set_activated(activated);
  command->mutable_input()->mutable_key()->set_mode(mode);
  return session->TestSendKey(command);
}

bool SendSpecialKey(commands::KeyEvent::SpecialKey special_key,
                    Session* session, commands::Command* command) {
  command->Clear();
  command->mutable_input()->set_type(commands::Input::SEND_KEY);
  command->mutable_input()->mutable_key()->set_special_key(special_key);
  return session->SendKey(command);
}

void SetSendCommandCommand(commands::SessionCommand::CommandType type,
                           commands::Command* command) {
  command->Clear();
  command->mutable_input()->set_type(commands::Input::SEND_COMMAND);
  command->mutable_input()->mutable_command()->set_type(type);
}

bool SendCommand(commands::SessionCommand::CommandType type, Session* session,
                 commands::Command* command) {
  SetSendCommandCommand(type, command);
  return session->SendCommand(command);
}

bool InsertCharacterCodeAndString(const char key_code,
                                  const absl::string_view key_string,
                                  Session* session,
                                  commands::Command* command) {
  command->Clear();
  commands::KeyEvent* key_event = command->mutable_input()->mutable_key();
  key_event->set_key_code(key_code);
  key_event->set_key_string(key_string);
  return session->InsertCharacter(command);
}

converter::Candidate* AddCandidate(const absl::string_view key,
                                   const absl::string_view value,
                                   Segment* segment) {
  converter::Candidate* candidate = segment->add_candidate();
  strings::Assign(candidate->key, key);
  strings::Assign(candidate->content_key, key);
  strings::Assign(candidate->value, value);
  return candidate;
}

converter::Candidate* AddMetaCandidate(const absl::string_view key,
                                       const absl::string_view value,
                                       Segment* segment) {
  converter::Candidate* candidate = segment->add_meta_candidate();
  strings::Assign(candidate->key, key);
  strings::Assign(candidate->content_key, key);
  strings::Assign(candidate->value, value);
  return candidate;
}

std::string GetComposition(const commands::Command& command) {
  if (!command.output().has_preedit()) {
    return "";
  }

  std::string preedit;
  for (size_t i = 0; i < command.output().preedit().segment_size(); ++i) {
    preedit.append(command.output().preedit().segment(i).value());
  }
  return preedit;
}

::testing::AssertionResult EnsurePreedit(const absl::string_view expected,
                                         const commands::Command& command) {
  if (!command.output().has_preedit()) {
    return ::testing::AssertionFailure() << "No preedit.";
  }
  std::string actual;
  for (size_t i = 0; i < command.output().preedit().segment_size(); ++i) {
    actual.append(command.output().preedit().segment(i).value());
  }
  if (expected == actual) {
    return ::testing::AssertionSuccess();
  }
  return ::testing::AssertionFailure()
         << "expected: " << expected << ", actual: " << actual;
}

::testing::AssertionResult EnsureSingleSegment(
    const absl::string_view expected, const commands::Command& command) {
  if (!command.output().has_preedit()) {
    return ::testing::AssertionFailure() << "No preedit.";
  }
  if (command.output().preedit().segment_size() != 1) {
    return ::testing::AssertionFailure()
           << "Not single segment. segment size: "
           << command.output().preedit().segment_size();
  }
  const commands::Preedit::Segment& segment =
      command.output().preedit().segment(0);
  if (!segment.has_value()) {
    return ::testing::AssertionFailure() << "No segment value.";
  }
  const absl::string_view actual = segment.value();
  if (expected == actual) {
    return ::testing::AssertionSuccess();
  }
  return ::testing::AssertionFailure()
         << "expected: " << expected << ", actual: " << actual;
}

::testing::AssertionResult EnsureSingleSegmentAndKey(
    const absl::string_view expected_value,
    const absl::string_view expected_key, const commands::Command& command) {
  if (!command.output().has_preedit()) {
    return ::testing::AssertionFailure() << "No preedit.";
  }
  if (command.output().preedit().segment_size() != 1) {
    return ::testing::AssertionFailure()
           << "Not single segment. segment size: "
           << command.output().preedit().segment_size();
  }
  const commands::Preedit::Segment& segment =
      command.output().preedit().segment(0);
  if (!segment.has_value()) {
    return ::testing::AssertionFailure() << "No segment value.";
  }
  if (!segment.has_key()) {
    return ::testing::AssertionFailure() << "No segment key.";
  }
  const std::string& actual_value = segment.value();
  const std::string& actual_key = segment.key();
  if (expected_value == actual_value && expected_key == actual_key) {
    return ::testing::AssertionSuccess();
  }
  return ::testing::AssertionFailure() << "expected_value: " << expected_value
                                       << ", actual_value: " << actual_value
                                       << ", expected_key: " << expected_key
                                       << ", actual_key: " << actual_key;
}

::testing::AssertionResult EnsureResult(const absl::string_view expected,
                                        const commands::Command& command) {
  if (!command.output().has_result()) {
    return ::testing::AssertionFailure() << "No result.";
  }
  if (!command.output().result().has_value()) {
    return ::testing::AssertionFailure() << "No result value.";
  }
  const std::string& actual = command.output().result().value();
  if (expected == actual) {
    return ::testing::AssertionSuccess();
  }
  return ::testing::AssertionFailure()
         << "expected: " << expected << ", actual: " << actual;
}

::testing::AssertionResult EnsureResultAndKey(
    const absl::string_view expected_value,
    const absl::string_view expected_key, const commands::Command& command) {
  if (!command.output().has_result()) {
    return ::testing::AssertionFailure() << "No result.";
  }
  if (!command.output().result().has_value()) {
    return ::testing::AssertionFailure() << "No result value.";
  }
  if (!command.output().result().has_key()) {
    return ::testing::AssertionFailure() << "No result value.";
  }
  const std::string& actual_value = command.output().result().value();
  const std::string& actual_key = command.output().result().key();
  if (expected_value == actual_value && expected_key == actual_key) {
    return ::testing::AssertionSuccess();
  }
  return ::testing::AssertionFailure() << "expected_value: " << expected_value
                                       << ", actual_value: " << actual_value
                                       << ", expected_key: " << expected_key
                                       << ", actual_key: " << actual_key;
}

::testing::AssertionResult TryUndoAndAssertSuccess(Session* session) {
  commands::Command command;
  session->RequestUndo(&command);
  if (!command.output().consumed()) {
    return ::testing::AssertionFailure() << "Not consumed.";
  }
  if (!command.output().has_callback()) {
    return ::testing::AssertionFailure() << "No callback.";
  }
  if (command.output().callback().session_command().type() !=
      commands::SessionCommand::UNDO) {
    return ::testing::AssertionFailure()
           << "Callback type is not Undo. Actual type: "
           << command.output().callback().session_command().type();
  }
  return ::testing::AssertionSuccess();
}

::testing::AssertionResult TryUndoAndAssertDoNothing(Session* session) {
  commands::Command command;
  session->RequestUndo(&command);
  if (command.output().consumed()) {
    return ::testing::AssertionFailure()
           << "Key event is consumed against expectation.";
  }
  return ::testing::AssertionSuccess();
}

#define EXPECT_PREEDIT(expected, command) \
  EXPECT_TRUE(EnsurePreedit(expected, command))
#define EXPECT_SINGLE_SEGMENT(expected, command) \
  EXPECT_TRUE(EnsureSingleSegment(expected, command))
#define EXPECT_SINGLE_SEGMENT_AND_KEY(expected_value, expected_key, command) \
  EXPECT_TRUE(EnsureSingleSegmentAndKey(expected_value, expected_key, command))
#define EXPECT_RESULT(expected, command) \
  EXPECT_TRUE(EnsureResult(expected, command))
#define EXPECT_RESULT_AND_KEY(expected_value, expected_key, command) \
  EXPECT_TRUE(EnsureResultAndKey(expected_value, expected_key, command))

void SwitchInputFieldType(commands::Context::InputFieldType type,
                          Session* session) {
  commands::Command command;
  SetSendCommandCommand(commands::SessionCommand::SWITCH_INPUT_FIELD_TYPE,
                        &command);
  command.mutable_input()->mutable_context()->set_input_field_type(type);
  EXPECT_TRUE(session->SendCommand(&command));
  EXPECT_EQ(session->context().composer().GetInputFieldType(), type);
}

bool SwitchCompositionModeCommand(commands::CompositionMode mode,
                                  Session* session,
                                  commands::Command* command) {
  SetSendCommandCommand(commands::SessionCommand::SWITCH_COMPOSITION_MODE,
                        command);
  command->mutable_input()->mutable_command()->set_composition_mode(mode);
  return session->SendCommand(command);
}

void SwitchCompositionMode(commands::CompositionMode mode, Session* session) {
  commands::Command command;
  EXPECT_TRUE(SwitchCompositionModeCommand(mode, session, &command));
}

void SetCustomKeymapForSession(absl::string_view custom_keymap_table,
                               Session* session) {
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(std::string(custom_keymap_table));

  auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
  session->SetConfig(config);
  session->SetKeyMapManager(key_map_manager);
}

}  // namespace

TEST(ZenzPromptBuilderTest, ExistingBuildFormatIsPreserved) {
  const ZenzPromptBuilder builder;

  const std::string left_context =
      "\xE4\xBB\x8A\xE6\x97\xA5\xE3\x81\xAF";  // Today + particle.
  const std::string reading = "\xE3\x81\xA6\xE3\x82\x93\xE3\x81\x8D";
  const std::string katakana = "\xE3\x83\x86\xE3\x83\xB3\xE3\x82\xAD";

  EXPECT_EQ(std::string("\xEE\xB8\x82") + left_context +
                std::string("\xEE\xB8\x80") + katakana +
                std::string("\xEE\xB8\x81"),
            builder.Build(left_context, reading));
}

TEST(ZenzPromptBuilderTest, BuildsV32ConditionFieldsAsciiOnly) {
  ZenzPromptOptions options;
  options.left_context = "left";
  options.profile = "profile";
  options.topic = "topic";
  options.style = "style";
  options.settings = "settings";

  const ZenzPromptBuilder builder;
  const std::string reading =
      "\xE3\x81\x93\xE3\x81\x86\xE3\x81\x9B\xE3\x81\x84";
  const std::string katakana =
      "\xE3\x82\xB3\xE3\x82\xA6\xE3\x82\xBB\xE3\x82\xA4";

  EXPECT_EQ(std::string("\xEE\xB8\x82") + "left" +
                std::string("\xEE\xB8\x83") + "profile" +
                std::string("\xEE\xB8\x84") + "topic" +
                std::string("\xEE\xB8\x85") + "style" +
                std::string("\xEE\xB8\x86") + "settings" +
                std::string("\xEE\xB8\x80") + katakana +
                std::string("\xEE\xB8\x81"),
            builder.Build(reading, options));
}

TEST(ZenzPromptBuilderTest, OmitsEmptyConditionFields) {
  ZenzPromptOptions options;
  options.left_context = "left";
  options.settings = "settings";

  const ZenzPromptBuilder builder;
  const std::string reading = "\xE3\x81\xA6\xE3\x81\x99\xE3\x81\xA8";
  const std::string katakana = "\xE3\x83\x86\xE3\x82\xB9\xE3\x83\x88";

  EXPECT_EQ(std::string("\xEE\xB8\x82") + "left" +
                std::string("\xEE\xB8\x86") + "settings" +
                std::string("\xEE\xB8\x80") + katakana +
                std::string("\xEE\xB8\x81"),
            builder.Build(reading, options));
}

TEST(ZenzPromptBuilderTest, SanitizesConditionFields) {
  ZenzPromptOptions options;
  options.left_context = std::string("left") + "\xEE\xB8\x80" + "\n";
  options.profile = std::string("profile") + "\xEE\xB8\x81" + "\t";
  options.topic = std::string(65, 'a');

  const ZenzPromptBuilder builder;
  const std::string reading = "\xE3\x81\xA6\xE3\x81\x99\xE3\x81\xA8";
  const std::string katakana = "\xE3\x83\x86\xE3\x82\xB9\xE3\x83\x88";

  EXPECT_EQ(std::string("\xEE\xB8\x82") + "left " +
                std::string("\xEE\xB8\x83") + "profile " +
                std::string("\xEE\xB8\x84") + std::string(64, 'a') +
                std::string("\xEE\xB8\x80") + katakana +
                std::string("\xEE\xB8\x81"),
            builder.Build(reading, options));
}

TEST(ZenzOutputValidatorTest,
     RestoresFullwidthWaveDashBeforeLiveCorrectionValidation) {
  EXPECT_EQ(ZenzOutputValidator::RestoreUserVisibleSymbolStyle(
                "う～ん", "う～ん", "う~ん"),
            "う～ん");
}

TEST(ZenzOutputValidatorTest,
     RestoresWaveDashWithoutDiscardingOtherZenzCorrection) {
  EXPECT_EQ(ZenzOutputValidator::RestoreUserVisibleSymbolStyle(
                "う～んむずかしい", "う～んむずかしい",
                "う~ん難しい"),
            "う～ん難しい");
}

TEST(ZenzOutputValidatorTest, PreservesIntentionalAsciiTilde) {
  EXPECT_EQ(ZenzOutputValidator::RestoreUserVisibleSymbolStyle(
                "う~ん", "う~ん", "う~ん"),
            "う~ん");
}

TEST(ZenzOutputValidatorTest,
     RestoresRawPreeditWaveDashEvenWhenMozcValueContainsAsciiTilde) {
  EXPECT_EQ(ZenzOutputValidator::RestoreUserVisibleSymbolStyle(
                "う～ん", "う~ん", "う~ん"),
            "う～ん");
}

TEST(ZenzOutputValidatorTest, RestoresWaveDashCodePointStyle) {
  EXPECT_EQ(ZenzOutputValidator::RestoreUserVisibleSymbolStyle(
                "う〜ん", "う〜ん", "う~ん"),
            "う〜ん");
}

class SessionTest : public testing::TestWithTempUserProfile {
 protected:
  void SetUp() override {
    mobile_request_ = std::make_unique<Request>();
    request_test_util::FillMobileRequest(mobile_request_.get());

    mock_data_engine_ = MockDataEngineFactory::Create().value();

    t13n_rewriter_ = std::make_unique<TransliterationRewriter>(
        dictionary::PosMatcher(mock_data_manager_.GetPosMatcherData()));
  }

  void TearDown() override {}

  void InsertCharacterChars(const absl::string_view chars, Session* session,
                            commands::Command* command) const {
    constexpr uint32_t kNoModifiers = 0;
    for (int i = 0; i < chars.size(); ++i) {
      command->Clear();
      command->mutable_input()->set_type(commands::Input::SEND_KEY);
      commands::KeyEvent* key_event = command->mutable_input()->mutable_key();
      key_event->set_key_code(chars[i]);
      key_event->set_modifiers(kNoModifiers);
      session->SendKey(command);
    }
  }

  void InsertCharacterCharsWithContext(const absl::string_view chars,
                                       const commands::Context& context,
                                       Session* session,
                                       commands::Command* command) const {
    constexpr uint32_t kNoModifiers = 0;
    for (size_t i = 0; i < chars.size(); ++i) {
      command->Clear();
      command->mutable_input()->set_type(commands::Input::SEND_KEY);
      *command->mutable_input()->mutable_context() = context;
      commands::KeyEvent* key_event = command->mutable_input()->mutable_key();
      key_event->set_key_code(chars[i]);
      key_event->set_modifiers(kNoModifiers);
      session->SendKey(command);
    }
  }

  void InsertCharacterString(const absl::string_view key_strings,
                             const absl::string_view chars, Session* session,
                             commands::Command* command) const {
    constexpr uint32_t kNoModifiers = 0;
    auto chars_it = chars.begin();
    for (const absl::string_view key : Utf8AsChars(key_strings)) {
      // MSVC fails to compile if this is spelled as
      // `CHECK_NE(chars_it, chars.end())`.
      CHECK(chars_it != chars.end());
      command->Clear();
      command->mutable_input()->set_type(commands::Input::SEND_KEY);
      commands::KeyEvent* key_event = command->mutable_input()->mutable_key();
      key_event->set_key_code(*chars_it++);
      key_event->set_modifiers(kNoModifiers);
      key_event->set_key_string(key);
      session->SendKey(command);
    }
  }

  // set result for "あいうえお"
  void SetAiueo(Segments* segments) {
    segments->Clear();
    Segment* segment;
    converter::Candidate* candidate;

    segment = segments->add_segment();
    segment->set_key("あいうえお");
    candidate = segment->add_candidate();
    candidate->key = "あいうえお";
    candidate->content_key = "あいうえお";
    candidate->value = "あいうえお";
    candidate = segment->add_candidate();
    candidate->key = "あいうえお";
    candidate->content_key = "あいうえお";
    candidate->value = "アイウエオ";
  }

  void InitSessionToDirect(Session* session) {
    InitSessionToPrecomposition(session);
    commands::Command command;
    session->IMEOff(&command);
  }

  void InitSessionToConversionWithAiueo(Session* session,
                                        MockConverter* converter) {
    InitSessionToPrecomposition(session);

    commands::Command command;
    InsertCharacterChars("aiueo", session, &command);
    const ConversionRequest request = CreateConversionRequest(*session);
    Segments segments;
    SetAiueo(&segments);
    FillT13Ns(request, &segments);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));

    command.Clear();
    EXPECT_TRUE(session->Convert(&command));
    EXPECT_EQ(session->context().state(), ImeContext::CONVERSION);
    Mock::VerifyAndClearExpectations(converter);
  }

  std::shared_ptr<MockConverter> CreateEngineConverterMock(
      MockEngine* mock_engine) {
    auto mock_converter = std::make_shared<MockConverter>();
    EXPECT_CALL(*mock_engine, CreateEngineConverter)
        .WillRepeatedly([mock_converter]() {
          return std::make_unique<engine::EngineConverter>(mock_converter);
        });
    return mock_converter;
  }

  void ExpectZenzReverseReading(MockConverter* converter,
                                absl::string_view surface,
                                absl::string_view reading) {
    Segments reverse_segments;
    Segment* segment = reverse_segments.add_segment();
    segment->set_key(surface);
    converter::Candidate* candidate = segment->add_candidate();
    candidate->key = std::string(surface);
    candidate->value = std::string(reading);
    EXPECT_CALL(*converter, StartReverseConversion(_, surface))
        .WillOnce(DoAll(SetArgPointee<0>(reverse_segments), Return(true)));
  }

  // TODO(matsuzakit): Set the session's state to PRECOMPOSITION.
  // Though the method name asserts "ToPrecomposition",
  // this method doesn't change session's state.
  void InitSessionToPrecomposition(Session* session) {
    InitSessionWithRequest(session, commands::Request::default_instance());
  }

  void InitSessionToPrecomposition(Session* session,
                                   const commands::Request& request) {
    InitSessionWithRequest(session, request);
  }

  void InitSessionWithRequest(Session* session,
                              const commands::Request& request) {
    session->SetRequest(request);
    auto table = std::make_shared<composer::Table>();
    table->InitializeWithRequestAndConfig(
        request, config::ConfigHandler::DefaultConfig());
    session->SetTable(table);
  }

  // set result for "like"
  void SetLike(Segments* segments) {
    Segment* segment;
    converter::Candidate* candidate;

    segments->Clear();
    segment = segments->add_segment();

    segment->set_key("ぃ");
    candidate = segment->add_candidate();
    candidate->value = "ぃ";

    candidate = segment->add_candidate();
    candidate->value = "ィ";

    segment = segments->add_segment();
    segment->set_key("け");
    candidate = segment->add_candidate();
    candidate->value = "家";
    candidate = segment->add_candidate();
    candidate->value = "け";
  }

  void FillT13Ns(const ConversionRequest& request, Segments* segments) {
    t13n_rewriter_->Rewrite(request, segments);
  }

  ConversionRequest CreateConversionRequest(const Session& session) {
    const ImeContext& context = session.context();
    return ConversionRequestBuilder()
        .SetComposer(context.composer())
        .SetRequestView(context.GetRequest())
        .SetContextView(context.client_context())
        .SetConfigView(context.GetConfig())
        .Build();
  }

  void SetupMockForReverseConversion(const absl::string_view kanji,
                                     const absl::string_view hiragana,
                                     MockConverter* converter) {
    // Set up Segments for reverse conversion.
    Segments reverse_segments;
    Segment* segment;
    segment = reverse_segments.add_segment();
    segment->set_key(kanji);
    converter::Candidate* candidate;
    candidate = segment->add_candidate();
    // For reverse conversion, key is the original kanji string.
    candidate->key = kanji;
    candidate->value = hiragana;
    EXPECT_CALL(*converter, StartReverseConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<0>(reverse_segments), Return(true)));
    // Set up Segments for forward conversion.
    Segments segments;
    segment = segments.add_segment();
    segment->set_key(hiragana);
    candidate = segment->add_candidate();
    candidate->key = hiragana;
    candidate->value = kanji;
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  }

  void SetupCommandForReverseConversion(const absl::string_view text,
                                        commands::Input* input) {
    input->Clear();
    input->set_type(commands::Input::SEND_COMMAND);
    input->mutable_command()->set_type(
        commands::SessionCommand::CONVERT_REVERSE);
    input->mutable_command()->set_text(text);
  }

  void SetupZeroQuerySuggestionReady(bool enable, Session* session,
                                     commands::Request* request,
                                     MockConverter* mock_converter) {
    InitSessionToPrecomposition(session);

    // Enable zero query suggest.
    request->set_zero_query_suggestion(enable);
    session->SetRequest(*request);

    // Type "google".
    commands::Command command;
    InsertCharacterChars("google", session, &command);

    {
      // Set up a mock conversion result.
      Segments segments;
      Segment* segment;
      segment = segments.add_segment();
      segment->set_key("google");
      segment->add_candidate()->value = "GOOGLE";
      EXPECT_CALL(*mock_converter, StartConversion(_, _))
          .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));
    }
    command.Clear();
    session->Convert(&command);

    {
      // Set up a mock suggestion result.
      Segments segments;
      Segment* segment;
      segment = segments.add_segment();
      segment->set_key("");
      AddCandidate("search", "search", segment);
      AddCandidate("input", "input", segment);
      EXPECT_CALL(*mock_converter, StartPrediction(_, _))
          .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));
    }

    {
      // Set up a mock prediction result.
      Segments segments;
      Segment* segment;
      segment = segments.add_segment();
      segment->set_key("");
      AddCandidate("search", "search", segment);
      AddCandidate("input", "input", segment);
      EXPECT_CALL(*mock_converter,
                  StartPredictionWithPreviousSuggestion(_, _, _))
          .WillRepeatedly(DoAll(SetArgPointee<2>(segments), Return(true)));
      EXPECT_CALL(*mock_converter, PrependCandidates(_, _, _))
          .WillRepeatedly(SetArgPointee<2>(segments));
    }
  }

  void SetupZeroQuerySuggestion(Session* session, commands::Request* request,
                                commands::Command* command,
                                MockConverter* converter) {
    SetupZeroQuerySuggestionReady(true, session, request, converter);
    command->Clear();
    session->Commit(command);
  }

  void SetUndoContext(Session* session, MockConverter* converter) {
    commands::Command command;
    Segments segments;

    {  // Create segments
      InsertCharacterChars("aiueo", session, &command);
      SetAiueo(&segments);
      // Don't use FillT13Ns(). It makes platform dependent segments.
      // TODO(hsumita): Makes FillT13Ns() independent from platforms.
      converter::Candidate* candidate;
      candidate = segments.mutable_segment(0)->add_candidate();
      candidate->value = "aiueo";
      candidate = segments.mutable_segment(0)->add_candidate();
      candidate->value = "AIUEO";
    }

    {  // Commit the composition to make an undo context.
      EXPECT_CALL(*converter, StartConversion(_, _))
          .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
      command.Clear();
      session->Convert(&command);
      EXPECT_FALSE(command.output().has_result());
      EXPECT_PREEDIT("あいうえお", command);

      EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
          .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
      command.Clear();

      session->Commit(&command);
      EXPECT_FALSE(command.output().has_preedit());
      EXPECT_RESULT("あいうえお", command);
      Mock::VerifyAndClearExpectations(converter);
    }
  }

  // IMPORTANT: Use std::unique_ptr and instantiate an object in SetUp() method
  //    if the target object should be initialized *AFTER* global settings
  //    such as user profile dir or global config are set up for unit test.
  //    If you directly define a variable here without std::unique_ptr, its
  //    constructor will be called *BEFORE* SetUp() is called.
  std::unique_ptr<Engine> mock_data_engine_;
  std::unique_ptr<TransliterationRewriter> t13n_rewriter_;
  std::unique_ptr<Request> mobile_request_;
  const testing::MockDataManager mock_data_manager_;
};

// This test is intentionally defined at this location so that this
// test can ensure that the first SetUp() initialized table object to
// the default state.  Please do not define another test before this.
// FYI, each TEST_F will be eventually expanded into a global variable
// and global variables in a single translation unit (source file) are
// always initialized in the order in which they are defined.
TEST_F(SessionTest, TestOfTestForSetup) {
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
  EXPECT_FALSE(config.has_use_auto_conversion())
      << "Global config should be initialized for each test fixture.";

  // Make sure that the default roman table is initialized.
  {
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);

    Session session(engine);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);
    commands::Command command;
    SendKey("a", &session, &command);
    EXPECT_SINGLE_SEGMENT("あ", command)
        << "Global Romaji table should be initialized for each test fixture.";
  }
}

TEST_F(SessionTest, KeymapCommandSequenceCommitAndImeOffFromComposition) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Composition\tCtrl Enter\tCommit|IMEOff\n",
      &session);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  SendKey("a", &session, &command);
  EXPECT_SINGLE_SEGMENT("あ", command);
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);

  command.Clear();
  EXPECT_TRUE(SendKey("Ctrl Enter", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT("あ", command);
  EXPECT_EQ(session.context().state(), ImeContext::DIRECT);
  EXPECT_EQ(command.output().mode(), commands::DIRECT);
}

TEST_F(SessionTest, KeymapCommandSequenceCrossesCompositionToConversion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Composition\tCtrl Enter\tConvert|ConvertNext\n",
      &session);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  EXPECT_SINGLE_SEGMENT_AND_KEY("あいうえお", "あいうえお", command);
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);

  const ConversionRequest request = CreateConversionRequest(session);
  Segments segments;
  SetAiueo(&segments);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  EXPECT_TRUE(SendKey("Ctrl Enter", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

  // Convert selects the first candidate, then ConvertNext advances to the
  // second candidate.
  EXPECT_SINGLE_SEGMENT("アイウエオ", command);

  Mock::VerifyAndClearExpectations(converter.get());
}

TEST_F(SessionTest, KeymapCommandSequenceCommitAndImeOffFromConversion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Conversion\tCtrl Enter\tCommit|IMEOff\n",
      &session);
  InitSessionToConversionWithAiueo(&session, converter.get());

  commands::Command command;
  EXPECT_TRUE(SendKey("Ctrl Enter", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT("あいうえお", command);
  EXPECT_EQ(session.context().state(), ImeContext::DIRECT);
  EXPECT_EQ(command.output().mode(), commands::DIRECT);
}

// Candidate-only must not suppress Japanese live conversion.  The backend
// mock represents a normal Japanese result; the real rewriter and the
// EngineConverter TOP1 policy are tested independently.
TEST_F(SessionTest, CandidateOnlyEnglishAllowsJapaneseLiveConversion) {
  for (const char* spelling : {"ai", "sora", "jest"}) {
    SCOPED_TRACE(spelling);
    MockEngine engine;
    std::shared_ptr<MockConverter> backend = CreateEngineConverterMock(&engine);
    Session session(engine);
    SessionTestPeer peer(session);
    InitSessionToPrecomposition(&session);
    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(false);
    config.set_use_zenz_live_correction(false);
    config.set_auto_switch_composition_mode(false);
    config.set_shift_key_mode_switch(config::Config::OFF);
    config.set_preedit_method(config::Config::ROMAN);
    config.set_session_keymap(config::Config::MSIME);
    config.set_enable_english_input_exceptions(true);
    auto* entry = config.add_english_input_exceptions();
    entry->set_input(spelling);
    entry->set_preferred(spelling == std::string("ai") ? "AI" :
                         spelling == std::string("sora") ? "Sora" : "Jest");
    entry->set_behavior(config::Config::EnglishInputException::CANDIDATE_ONLY);
    session.SetConfig(config);
    commands::Command command;
    InsertCharacterChars(spelling, &session, &command);
    ASSERT_EQ(session.context().composer().GetRawString(), spelling);
    ASSERT_EQ(session.context().state(), ImeContext::COMPOSITION);
    config.set_use_live_conversion(true);
    session.SetConfig(config);
    session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
    EXPECT_CALL(*backend, StartConversion(_, _))
        .WillOnce([](const ConversionRequest& request, Segments* segments) {
          segments->InitForConvert(request.key());
          AddCandidate(request.key(), "通常日本語候補",
                       segments->mutable_conversion_segment(0));
          return true;
        });
    command.Clear();
    ASSERT_TRUE(peer.MaybeStartLiveConversion(&command));
    EXPECT_TRUE(peer.live_conversion_active_());
    EXPECT_TRUE(command.output().live_conversion());
    EXPECT_PREEDIT("通常日本語候補", command);
    Mock::VerifyAndClearExpectations(backend.get());
  }
}

// The same keystrokes without an enabled exception must still use ordinary
// live conversion.  This guards against broad suppression of Roman input.
TEST_F(SessionTest, CandidateOnlyLiveGuardIsDisabledWithDictionary) {
  MockEngine engine;
  std::shared_ptr<MockConverter> backend = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(false);
  config.set_auto_switch_composition_mode(false);
  config.set_shift_key_mode_switch(config::Config::OFF);
  config.set_preedit_method(config::Config::ROMAN);
  config.set_session_keymap(config::Config::MSIME);
  config.set_enable_english_input_exceptions(false);
  auto* entry = config.add_english_input_exceptions();
  entry->set_input("jest");
  entry->set_preferred("Jest");
  entry->set_behavior(
      config::Config::EnglishInputException::CANDIDATE_ONLY);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterChars("jest", &session, &command);
  ASSERT_EQ(session.context().state(), ImeContext::COMPOSITION);
  ASSERT_EQ(session.context().composer().GetRawString(), "jest");
  ASSERT_NE(session.context().composer().GetStringForPreedit(), "Jest");

  config.set_use_live_conversion(true);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
  EXPECT_CALL(*backend, StartConversion(_, _))
      .WillOnce([](const ConversionRequest& request, Segments* segments) {
        segments->InitForConvert(request.key());
        AddCandidate(request.key(), "通常変換",
                     segments->mutable_conversion_segment(0));
        return true;
      });
  command.Clear();
  ASSERT_TRUE(peer.MaybeStartLiveConversion(&command));
  EXPECT_TRUE(peer.live_conversion_active_());
  EXPECT_TRUE(command.output().live_conversion());
  Mock::VerifyAndClearExpectations(backend.get());
}

// Regression: live conversion must forward the same left context as ordinary
// conversion.  ConvertWithPreferences(composer, preferences) silently supplies
// an empty Context and prevents ni/shika correction after committed text.
TEST_F(SessionTest, LiveConversionPreservesClientContext) {
  MockEngine engine;
  std::shared_ptr<MockConverter> backend = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(false);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);
  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  ASSERT_EQ(session.context().state(), ImeContext::COMPOSITION);
  ASSERT_EQ(session.context().composer().GetQueryForConversion(), "あいうえお");

  config.set_use_live_conversion(true);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
  session_peer.context_()->mutable_client_context()->set_preceding_text("API ");

  EXPECT_CALL(*backend, StartConversion(_, _))
      .WillOnce([](const ConversionRequest& request, Segments* segments) {
        EXPECT_EQ(request.context().preceding_text(), "API ");
        segments->InitForConvert(request.key());
        Segment* segment = segments->mutable_conversion_segment(0);
        AddCandidate(request.key(), "あいうえお", segment);
        return true;
      });
  command.Clear();
  ASSERT_TRUE(session_peer.MaybeStartLiveConversion(&command));
  EXPECT_TRUE(command.output().live_conversion());
}

TEST_F(SessionTest, PostalLiveFirstSpaceKeepsTheNumberThenTheAddress) {
  for (const char* key : {"1000001", "100-0001"}) {
    SCOPED_TRACE(key);
    MockEngine engine;
    std::shared_ptr<MockConverter> backend = CreateEngineConverterMock(&engine);
    Session session(engine);
    SessionTestPeer session_peer(session);
    InitSessionToPrecomposition(&session);
    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(false);
    config.set_use_zip_code_conversion(true);
    config.set_session_keymap(config::Config::MSIME);
    session.SetConfig(config);
    commands::Command command;
    InsertCharacterString(key, key, &session, &command);
    ASSERT_EQ(session.context().state(), ImeContext::COMPOSITION);
    ASSERT_EQ(session.context().composer().GetQueryForConversion(), key);

    config.set_use_live_conversion(true);
    session.SetConfig(config);
    session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
    EXPECT_CALL(*backend, StartConversion(_, _))
        .WillOnce([&](const ConversionRequest& request, Segments* segments) {
          EXPECT_TRUE(request.options().use_zip_code_conversion);
          if (std::string(key).size() == 7) {
            EXPECT_TRUE(request.options().enable_hyphenless_zipcode_alias);
          }
          segments->InitForConvert(request.key());
          Segment* seg = segments->mutable_conversion_segment(0);
          AddCandidate(key, "東京都千代田区千代田", seg);
          AddCandidate(key, key, seg);
          return true;
        });
    command.Clear();
    ASSERT_TRUE(session_peer.MaybeStartLiveConversion(&command));
    ASSERT_TRUE(session_peer.live_conversion_active_());
    EXPECT_TRUE(command.output().live_conversion());
    EXPECT_PREEDIT(key, command);
    Mock::VerifyAndClearExpectations(backend.get());
    EXPECT_CALL(*backend, StartConversion(_, _)).Times(0);

    command.Clear();
    ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::SPACE, &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_FALSE(session_peer.live_conversion_active_());
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
    ASSERT_TRUE(command.output().has_candidate_window());
    ASSERT_GE(command.output().candidate_window().candidate_size(), 2);
    // The first Space keeps the number on screen chosen, the address just
    // below it in the list; the next Space chooses the address.
    EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
    EXPECT_PREEDIT(key, command);
    command.Clear();
    ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::SPACE, &session, &command));
    EXPECT_EQ(command.output().candidate_window().focused_index(), 1);
    EXPECT_PREEDIT("東京都千代田区千代田", command);
  }
}

TEST_F(SessionTest, PostalFirstSpaceShowsCandidateWindowInLiveMode) {
  for (const char* key : {"1000001", "100-0001"}) {
    MockEngine engine;
    std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
    Session session(engine);
    InitSessionToPrecomposition(&session);
    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(true);
    session.SetConfig(config);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .Times(::testing::AnyNumber())
        .WillRepeatedly(Return(false));
    commands::Command command;
    InsertCharacterString(key, key, &session, &command);
    Mock::VerifyAndClearExpectations(converter.get());
    Segments segments;
    segments.InitForConvert(key);
    Segment* segment = segments.mutable_conversion_segment(0);
    AddCandidate(key, key, segment);
    AddCandidate(key, "東京都千代田区千代田", segment);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    command.Clear();
    ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::SPACE, &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
    ASSERT_TRUE(command.output().has_candidate_window());
    ASSERT_GE(command.output().candidate_window().candidate_size(), 2);
  }
}

// Live conversion on, the reading shown (digits that live conversion does
// not convert): Space opens the list with the first chosen, postal code or
// not.
TEST_F(SessionTest, LiveSpaceOnDigitsOpensTheListWithZipcodeDisabled) {
  MockEngine engine;
  std::shared_ptr<MockConverter> backend = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_use_zip_code_conversion(false);
  config.set_show_candidate_window_on_initial_conversion(false);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
  EXPECT_CALL(*backend, StartConversion(_, _))
      .Times(::testing::AnyNumber())
      .WillRepeatedly(Return(false));
  commands::Command command;
  InsertCharacterString("1000001", "1000001", &session, &command);
  ASSERT_EQ(session.context().state(), ImeContext::COMPOSITION);
  Mock::VerifyAndClearExpectations(backend.get());

  Segments segments;
  segments.InitForConvert("1000001");
  Segment* segment = segments.mutable_conversion_segment(0);
  AddCandidate("1000001", "1000001", segment);
  AddCandidate("1000001", "東京都千代田区千代田", segment);
  EXPECT_CALL(*backend, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  command.Clear();
  ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::SPACE, &session, &command));
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
}

TEST_F(SessionTest, PostalLiveSentenceKeepsZipCandidatesWithoutReconversion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> backend = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_zip_code_conversion(true);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);
  commands::Command command;
  InsertCharacterChars("kyouha1000001desu", &session, &command);
  ASSERT_EQ(session.context().state(), ImeContext::COMPOSITION);
  ASSERT_EQ(session.context().composer().GetQueryForConversion(),
            "きょうは1000001です");

  config.set_use_live_conversion(true);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
  EXPECT_CALL(*backend, StartConversion(_, _))
      .WillOnce([](const ConversionRequest& request, Segments* segments) {
        EXPECT_TRUE(request.options().use_zip_code_conversion);
        EXPECT_TRUE(request.options().enable_hyphenless_zipcode_alias);
        segments->Clear();
        Segment* head = segments->add_segment();
        head->set_key("きょうは");
        AddCandidate("きょうは", "今日は", head);
        Segment* zipcode = segments->add_segment();
        zipcode->set_key("1000001");
        AddCandidate("1000001", "東京都千代田区千代田", zipcode);
        AddCandidate("1000001", "1000001", zipcode);
        Segment* tail = segments->add_segment();
        tail->set_key("です");
        AddCandidate("です", "です", tail);
        return true;
      });
  command.Clear();
  ASSERT_TRUE(session_peer.MaybeStartLiveConversion(&command));
  ASSERT_TRUE(session_peer.live_conversion_active_());
  EXPECT_PREEDIT("今日は1000001です", command);
  Mock::VerifyAndClearExpectations(backend.get());
  EXPECT_CALL(*backend, StartConversion(_, _)).Times(0);

  // Space uses the existing segments, instead of rebuilding the candidate
  // list. Candidate movement is normally local to the focused segment.
  command.Clear();
  ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::SPACE, &session, &command));
  EXPECT_FALSE(session_peer.live_conversion_active_());
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_PREEDIT("今日は1000001です", command);

  command.Clear();
  ASSERT_TRUE(session.SegmentFocusRight(&command));
  command.Clear();
  ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::SPACE, &session, &command));
  EXPECT_PREEDIT("今日は東京都千代田区千代田です", command);
}

TEST_F(SessionTest, SuppressLiveConversionPreservesExplicitConversion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Capability capability;
  capability.set_suppress_live_conversion(true);
  session.set_client_capability(capability);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_auto_conversion(false);
  config.set_use_live_conversion(true);
  config.set_use_zenz_live_correction(false);
  config.set_live_conversion_min_key_length(1);
  session.SetConfig(config);

  EXPECT_CALL(*converter, StartConversion(_, _)).Times(0);
  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  EXPECT_FALSE(command.output().live_conversion());
  EXPECT_FALSE(command.output().live_conversion_pending());
  EXPECT_FALSE(command.output().pre_live_conversion_reading());
  EXPECT_TRUE(EnsurePreedit("あ", command));
  ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::ENTER, &session, &command));
  EXPECT_RESULT("あ", command);
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);

  // A configured debounce delay must not reserve a live conversion either.
  session.SetConfig(config);
  InsertCharacterString("あ", "a", &session, &command);
  EXPECT_FALSE(command.output().live_conversion());
  EXPECT_FALSE(command.output().live_conversion_pending());
  EXPECT_FALSE(command.output().pre_live_conversion_reading());
  EXPECT_TRUE(EnsurePreedit("あ", command));
  ASSERT_TRUE(Mock::VerifyAndClearExpectations(converter.get()));

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("あ");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->key = "あ";
  candidate->content_key = "あ";
  candidate->value = "亜";
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  command.Clear();
  ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::SPACE, &session, &command));
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_FALSE(command.output().live_conversion());
  EXPECT_TRUE(EnsurePreedit("亜", command));
}

TEST_F(SessionTest, LiveConversionUsesDefaultMinKeyLength) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  session.SetConfig(config);

  EXPECT_CALL(*converter, StartConversion(_, _)).Times(0);

  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);

  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  EXPECT_FALSE(command.output().live_conversion());
  EXPECT_FALSE(command.output().live_conversion_pending());
  EXPECT_TRUE(command.output().pre_live_conversion_reading());
  EXPECT_TRUE(EnsurePreedit("あ", command));
}

TEST_F(SessionTest, LiveConversionAllowsSingleCharacterWhenMinKeyLengthIsOne) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  session.SetConfig(config);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("あ");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->key = "あ";
  candidate->content_key = "あ";
  candidate->value = "亜";

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);

  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_TRUE(command.output().live_conversion());
  EXPECT_FALSE(command.output().pre_live_conversion_reading());
  EXPECT_TRUE(EnsurePreedit("亜", command));
}

TEST_F(SessionTest,
       LiveConversionDoesNotKeepPendingOverlayForShortSokuonInterjection) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  session.SetConfig(config);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(::testing::AnyNumber())
      .WillRepeatedly(Return(false));

  commands::Command command;
  InsertCharacterString("あっ", "aa", &session, &command);

  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "あっ");
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  EXPECT_FALSE(command.output().live_conversion());
  EXPECT_FALSE(command.output().live_conversion_pending());
  EXPECT_PREEDIT("あっ", command);
}

TEST_F(SessionTest, LiveConversionRecoversAfterTransientSokuonPrefix) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  session.SetConfig(config);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(::testing::AnyNumber())
      .WillRepeatedly(Return(false));

  commands::Command command;
  InsertCharacterString("くさっ", "aaa", &session, &command);

  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "くさっ");
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  EXPECT_TRUE(command.output().live_conversion());
  EXPECT_TRUE(command.output().live_conversion_pending());
  EXPECT_PREEDIT("くさっ", command);

  Mock::VerifyAndClearExpectations(converter.get());

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("くさって");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->key = "くさって";
  candidate->content_key = "くさって";
  candidate->value = "腐って";

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(AtLeast(1))
      .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  InsertCharacterString("て", "a", &session, &command);

  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "くさって");
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_TRUE(session_peer.live_conversion_active_());
  EXPECT_TRUE(command.output().live_conversion());
  EXPECT_FALSE(command.output().live_conversion_pending());
  EXPECT_PREEDIT("腐って", command);
}

// With live conversion, Shift+Enter (bound to commit the first suggestion)
// commits the text shown, as Enter does: the shown text is the conversion.
TEST_F(SessionTest, ShiftEnterCommitsShownTextDuringLiveConversion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_use_zenz_live_correction(false);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("あ");
  AddCandidate("あ", "亜", live_segment);

  Segments suggestion_segments;
  Segment* suggestion_segment = suggestion_segments.add_segment();
  suggestion_segment->set_key("あ");
  AddCandidate("あ", "ありがとう", suggestion_segment);
  AddCandidate("あ", "ありがたい", suggestion_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(suggestion_segments), Return(true)));

  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "ありがとう");
  Mock::VerifyAndClearExpectations(converter.get());

  EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _))
      .WillOnce(Return(true));
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(SetArgPointee<1>(Segments()));
  command.Clear();
  ASSERT_TRUE(SendKey("Shift Enter", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT("亜", command);
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
}

// A passive suggestion is a user-visible interaction target in both pending
// and materialized live conversion.  Conversion's fallback Down behavior
// differs by keymap; the visible suggestion's explicit Down rule must win.
// The Mac keymaps (KOTOERI, MACOS) have a LiveConversion rule for Down,
// which wins over both: Down opens the conversion candidates there (see
// DownDuringLiveConversionOpensConversionCandidates).
TEST_F(SessionTest, LiveSuggestionDownUsesSuggestionRuleAcrossKeymaps) {
  for (const auto keymap_type : {config::Config::ATOK,
                                 config::Config::MOBILE,
                                 config::Config::CHROMEOS}) {
    SCOPED_TRACE(static_cast<int>(keymap_type));
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);
    Session session(engine);
    InitSessionToPrecomposition(&session);

    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(true);
    config.set_live_conversion_min_key_length(1);
    config.set_use_zenz_live_correction(false);
    config.set_session_keymap(keymap_type);
    session.SetConfig(config);
    session.SetKeyMapManager(
        std::make_shared<keymap::KeyMapManager>(config));

    Segments live_segments;
    Segment* live_segment = live_segments.add_segment();
    live_segment->set_key("あ");
    AddCandidate("あ", "亜", live_segment);

    Segments suggestion_segments;
    Segment* suggestion_segment = suggestion_segments.add_segment();
    suggestion_segment->set_key("あ");
    AddCandidate("あ", "ありがとう", suggestion_segment);
    AddCandidate("あ", "ありがたい", suggestion_segment);

    EXPECT_CALL(*converter, StartConversion(_, _))
        .Times(1)
        .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));
    EXPECT_CALL(*converter, StartPrediction(_, _))
        .Times(1)
        .WillOnce(DoAll(SetArgPointee<1>(suggestion_segments), Return(true)));

    commands::Command command;
    InsertCharacterString("あ", "a", &session, &command);
    ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
    ASSERT_TRUE(command.output().has_candidate_window());
    ASSERT_EQ(command.output().candidate_window().candidate(0).value(),
              "ありがとう");
    Mock::VerifyAndClearExpectations(converter.get());

    EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
        .Times(0);
    EXPECT_CALL(*converter, FocusSegmentValue(_, 0, _))
        .Times(AtLeast(1))
        .WillRepeatedly(Return(true));
    command.Clear();
    ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::DOWN, &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_PREEDIT("ありがとう", command);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
    ASSERT_TRUE(command.output().has_candidate_window());
    EXPECT_EQ(command.output().candidate_window().category(),
              commands::PREDICTION);
    EXPECT_TRUE(command.output().candidate_window().has_focused_index());
    Mock::VerifyAndClearExpectations(converter.get());
  }
}

// A generic Conversion binding is a fallback, not an explicit override of
// the displayed Suggestion interaction target.  With live conversion that
// target's CommitFirstSuggestion commits the text shown.
TEST_F(SessionTest, VisibleSuggestionOverridesCustomConversionBinding) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_use_zenz_live_correction(false);
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Conversion\tShift Enter\tCommit\n"
      "Suggestion\tShift Enter\tCommitFirstSuggestion\n");
  session.SetConfig(config);
  session.SetKeyMapManager(
      std::make_shared<keymap::KeyMapManager>(config));

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("あ");
  AddCandidate("あ", "亜", live_segment);
  Segments suggestions;
  Segment* suggestion_segment = suggestions.add_segment();
  suggestion_segment->set_key("あ");
  AddCandidate("あ", "ありがとう", suggestion_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(suggestions), Return(true)));
  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  Mock::VerifyAndClearExpectations(converter.get());

  EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _))
      .WillOnce(Return(true));
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(SetArgPointee<1>(Segments()));
  command.Clear();
  ASSERT_TRUE(SendKey("Shift Enter", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT("亜", command);
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
}

// An explicit LiveConversion binding takes precedence over both the visible
// Suggestion and the generic Conversion fallback.
TEST_F(SessionTest, ExplicitLiveConversionBindingOverridesSuggestion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_use_zenz_live_correction(false);
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Conversion\tShift Enter\tCommit\n"
      "Suggestion\tShift Enter\tCommitFirstSuggestion\n"
      "LiveConversion\tShift Enter\tCommit\n");
  session.SetConfig(config);
  session.SetKeyMapManager(
      std::make_shared<keymap::KeyMapManager>(config));

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("あ");
  AddCandidate("あ", "亜", live_segment);
  Segments suggestions;
  Segment* suggestion_segment = suggestions.add_segment();
  suggestion_segment->set_key("あ");
  AddCandidate("あ", "ありがとう", suggestion_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(suggestions), Return(true)));
  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  Mock::VerifyAndClearExpectations(converter.get());

  EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _))
      .WillOnce(Return(true));
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(SetArgPointee<1>(Segments()));
  command.Clear();
  ASSERT_TRUE(SendKey("Shift Enter", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT("亜", command);
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
}

// A macro is not silently imported across the Composition/Conversion state
// boundary.  The Conversion binding must remain the fallback in this case.
TEST_F(SessionTest, MultiStepSuggestionMacroDoesNotCrossLiveState) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_use_zenz_live_correction(false);
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Conversion\tShift Enter\tCommit\n"
      "Suggestion\tShift Enter\tCommitFirstSuggestion|IMEOff\n");
  session.SetConfig(config);
  session.SetKeyMapManager(
      std::make_shared<keymap::KeyMapManager>(config));

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("あ");
  AddCandidate("あ", "亜", live_segment);
  Segments suggestions;
  Segment* suggestion_segment = suggestions.add_segment();
  suggestion_segment->set_key("あ");
  AddCandidate("あ", "ありがとう", suggestion_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(suggestions), Return(true)));
  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  Mock::VerifyAndClearExpectations(converter.get());

  EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _))
      .WillOnce(Return(true));
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(SetArgPointee<1>(Segments()));
  command.Clear();
  ASSERT_TRUE(SendKey("Shift Enter", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT("亜", command);
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
}

// Stale suggestion candidates must never be committed through the hidden
// CONVERSION converter, even if the old candidate window remains cached.
TEST_F(SessionTest, StaleLiveSuggestionSnapshotCannotCommit) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_use_zenz_live_correction(false);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("あ");
  AddCandidate("あ", "亜", live_segment);
  Segments suggestions;
  Segment* suggestion_segment = suggestions.add_segment();
  suggestion_segment->set_key("あ");
  AddCandidate("あ", "ありがとう", suggestion_segment);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(suggestions), Return(true)));

  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  ASSERT_TRUE(command.output().has_candidate_window());
  Mock::VerifyAndClearExpectations(converter.get());

  ASSERT_NE(peer.live_conversion_suggestion_context_().get(), nullptr);
  peer.live_conversion_suggestion_context_()->mutable_composer()->Reset();

  EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _)).Times(0);
  command.Clear();
  ASSERT_TRUE(session.CommitFirstSuggestion(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
}

// Undo after committing a live suggestion restores a serviceable
// composition/suggestion context rather than the hidden converted value.
TEST_F(SessionTest, UndoAfterLiveSuggestionCommitRestoresComposition) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_use_zenz_live_correction(false);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("あ");
  AddCandidate("あ", "亜", live_segment);
  Segments suggestions;
  Segment* suggestion_segment = suggestions.add_segment();
  suggestion_segment->set_key("あ");
  AddCandidate("あ", "ありがとう", suggestion_segment);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(suggestions), Return(true)));

  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  Mock::VerifyAndClearExpectations(converter.get());

  EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _))
      .WillOnce(Return(true));
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(SetArgPointee<1>(Segments()));
  command.Clear();
  ASSERT_TRUE(session.CommitFirstSuggestion(&command));
  EXPECT_RESULT("ありがとう", command);
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  Mock::VerifyAndClearExpectations(converter.get());

  command.Clear();
  ASSERT_TRUE(session.Undo(&command));
  EXPECT_TRUE(command.output().has_deletion_range());
  EXPECT_EQ(command.output().deletion_range().offset(), -5);
  EXPECT_EQ(command.output().deletion_range().length(), 5);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  EXPECT_PREEDIT("あ", command);
}

// The Zenz live-conversion fallback is not an override unless the actual
// ZenzConversion table has a rule for this key.  The displayed suggestion
// remains the Shift+Enter interaction target when Zenz is visible, which
// with live conversion commits the text shown (Zenz's fix).
TEST_F(SessionTest, VisibleZenzDoesNotEraseSuggestionBinding) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_use_zenz_live_correction(false);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("あ");
  AddCandidate("あ", "亜", live_segment);
  Segments suggestions;
  Segment* suggestion_segment = suggestions.add_segment();
  suggestion_segment->set_key("あ");
  AddCandidate("あ", "ありがとう", suggestion_segment);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(suggestions), Return(true)));

  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  Mock::VerifyAndClearExpectations(converter.get());

  peer.zenz_live_visible_generation_() = 1;
  peer.zenz_live_key_() = "あ";
  peer.zenz_live_value_() = "唖";
  peer.zenz_live_mozc_value_() = "亜";
  peer.live_conversion_key_() = "あ";
  peer.live_conversion_value_() = "亜";

  command.Clear();
  ASSERT_TRUE(SendKey("Shift Enter", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT("唖", command);
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
}

// Failed backend commits must not discard a visible suggestion, converted
// preedit, live state, or Undo history. Retrying the same key must still work.
TEST_F(SessionTest, FailedLiveSuggestionCommitIsAtomicAndRetryable) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_use_zenz_live_correction(false);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("あ");
  AddCandidate("あ", "亜", live_segment);
  Segments suggestions;
  Segment* suggestion_segment = suggestions.add_segment();
  suggestion_segment->set_key("あ");
  AddCandidate("あ", "ありがとう", suggestion_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(suggestions), Return(true)));
  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  ASSERT_TRUE(peer.live_conversion_active_());
  ASSERT_TRUE(command.output().has_candidate_window());
  Mock::VerifyAndClearExpectations(converter.get());

  const size_t undo_count = peer.undo_contexts_().size();
  EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _))
      .WillOnce(Return(false));
  EXPECT_CALL(*converter, FinishConversion(_, _)).Times(0);
  command.Clear();
  ASSERT_TRUE(session.CommitFirstSuggestion(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "あ");
  EXPECT_TRUE(peer.live_conversion_active_());
  EXPECT_EQ(peer.undo_contexts_().size(), undo_count);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().category(),
            commands::SUGGESTION);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "ありがとう");
  EXPECT_PREEDIT("亜", command);
  Mock::VerifyAndClearExpectations(converter.get());

  EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _))
      .WillOnce(Return(true));
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(SetArgPointee<1>(Segments()));
  command.Clear();
  ASSERT_TRUE(session.CommitFirstSuggestion(&command));
  EXPECT_RESULT("ありがとう", command);
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  EXPECT_EQ(peer.undo_contexts_().size(), undo_count + 1);
}

TEST_F(SessionTest, FailedOrdinarySuggestionCommitPreservesCandidates) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(false);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  Segments suggestions;
  Segment* suggestion_segment = suggestions.add_segment();
  suggestion_segment->set_key("あ");
  AddCandidate("あ", "ありがとう", suggestion_segment);
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(suggestions), Return(true)));

  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);
  ASSERT_EQ(session.context().state(), ImeContext::COMPOSITION);
  ASSERT_TRUE(command.output().has_candidate_window());
  Mock::VerifyAndClearExpectations(converter.get());

  const size_t undo_count = peer.undo_contexts_().size();
  EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _))
      .WillOnce(Return(false));
  EXPECT_CALL(*converter, FinishConversion(_, _)).Times(0);
  command.Clear();
  ASSERT_TRUE(SendKey("Shift Enter", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  EXPECT_EQ(peer.undo_contexts_().size(), undo_count);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().category(),
            commands::SUGGESTION);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "ありがとう");
  Mock::VerifyAndClearExpectations(converter.get());

  EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _))
      .WillOnce(Return(true));
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(SetArgPointee<1>(Segments()));
  command.Clear();
  ASSERT_TRUE(SendKey("Shift Enter", &session, &command));
  EXPECT_RESULT("ありがとう", command);
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
}

TEST_F(SessionTest, FailedLiveSuggestionCommitKeepsVisibleZenz) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_use_zenz_live_correction(false);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("あ");
  AddCandidate("あ", "亜", live_segment);
  Segments suggestions;
  Segment* suggestion_segment = suggestions.add_segment();
  suggestion_segment->set_key("あ");
  AddCandidate("あ", "ありがとう", suggestion_segment);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(suggestions), Return(true)));
  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  Mock::VerifyAndClearExpectations(converter.get());

  peer.zenz_live_visible_generation_() = 1;
  peer.zenz_live_key_() = "あ";
  peer.zenz_live_value_() = "唖";
  peer.zenz_live_mozc_value_() = "亜";
  peer.live_conversion_key_() = "あ";
  peer.live_conversion_value_() = "亜";

  EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _))
      .WillOnce(Return(false));
  EXPECT_CALL(*converter, FinishConversion(_, _)).Times(0);
  command.Clear();
  ASSERT_TRUE(session.CommitFirstSuggestion(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_TRUE(peer.live_conversion_active_());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_EQ(peer.zenz_live_value_(), "唖");
  EXPECT_PREEDIT("唖", command);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "ありがとう");
}

TEST_F(SessionTest, LiveConversionAttachesPassiveSuggestionCandidateWindow) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("あ");
  AddCandidate("あ", "亜", live_segment);
  AddCandidate("あ", "阿", live_segment);

  Segments suggestion_segments;
  Segment* suggestion_segment = suggestion_segments.add_segment();
  suggestion_segment->set_key("あ");
  AddCandidate("あ", "ありがとう", suggestion_segment);
  AddCandidate("あ", "ありがたい", suggestion_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(suggestion_segments), Return(true)));

  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);

  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_TRUE(session_peer.live_conversion_active_());
  EXPECT_TRUE(command.output().live_conversion());
  EXPECT_TRUE(EnsurePreedit("亜", command));
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().category(),
            commands::SUGGESTION);
  EXPECT_FALSE(command.output().candidate_window().has_focused_index());
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 2);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "ありがとう");
  EXPECT_EQ(command.output().candidate_window().candidate(1).value(),
            "ありがたい");

  // Tab walks the list that is on screen: the first Tab selects its first
  // row and the next one moves down.  Neither predicts again.
  Mock::VerifyAndClearExpectations(converter.get());
  EXPECT_CALL(*converter, StartPrediction(_, _)).Times(0);
  EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .Times(0);

  command.Clear();
  EXPECT_TRUE(SendSpecialKey(commands::KeyEvent::TAB, &session, &command));
  EXPECT_FALSE(session_peer.live_conversion_active_());
  EXPECT_FALSE(command.output().live_conversion());
  EXPECT_PREEDIT("ありがとう", command);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);

  command.Clear();
  EXPECT_TRUE(SendSpecialKey(commands::KeyEvent::TAB, &session, &command));
  EXPECT_PREEDIT("ありがたい", command);

  // → leaves the list for the ordinary conversion of the reading, with the
  // segment's candidates shown at once.
  Mock::VerifyAndClearExpectations(converter.get());
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));
  command.Clear();
  EXPECT_TRUE(SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command));
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_PREEDIT("亜", command);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().category(),
            commands::CONVERSION);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "亜");

  // Space then picks the segment's next candidate, as before.
  command.Clear();
  EXPECT_TRUE(SendSpecialKey(commands::KeyEvent::SPACE, &session, &command));
  EXPECT_PREEDIT("阿", command);
}

TEST_F(SessionTest, LiveConversionSpaceConvertsTheTextNotThePredictions) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("あ");
  AddCandidate("あ", "亜", live_segment);
  AddCandidate("あ", "阿", live_segment);

  Segments suggestion_segments;
  Segment* suggestion_segment = suggestion_segments.add_segment();
  suggestion_segment->set_key("あ");
  AddCandidate("あ", "ありがとう", suggestion_segment);
  AddCandidate("あ", "ありがたい", suggestion_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(suggestion_segments), Return(true)));

  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);

  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_TRUE(session_peer.live_conversion_active_());
  EXPECT_TRUE(command.output().live_conversion());
  EXPECT_TRUE(EnsurePreedit("亜", command));
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().category(),
            commands::SUGGESTION);
  EXPECT_FALSE(command.output().candidate_window().has_focused_index());
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 2);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "ありがとう");
  EXPECT_EQ(command.output().candidate_window().candidate(1).value(),
            "ありがたい");

  // Space is conversion: it opens the candidates of the text, with the text
  // on screen chosen, and never goes into the predictions listed under it.
  Mock::VerifyAndClearExpectations(converter.get());
  EXPECT_CALL(*converter, StartPrediction(_, _)).Times(0);
  EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .Times(0);

  command.Clear();
  EXPECT_TRUE(SendSpecialKey(commands::KeyEvent::SPACE, &session, &command));
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_PREEDIT("亜", command);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().category(),
            commands::CONVERSION);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "亜");
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);

  // The next Space goes to the next candidate of the text.
  command.Clear();
  EXPECT_TRUE(SendSpecialKey(commands::KeyEvent::SPACE, &session, &command));
  EXPECT_PREEDIT("阿", command);
  EXPECT_EQ(command.output().candidate_window().category(),
            commands::CONVERSION);
  EXPECT_EQ(command.output().candidate_window().focused_index(), 1);
}

TEST_F(SessionTest,
       PendingRomanSuggestionRefreshStopsAfterTwoUnresolvedCharacters) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_preedit_method(config::Config::ROMAN);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(2);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  Segments suggestion_l;
  Segment* suggestion_l_segment = suggestion_l.add_segment();
  suggestion_l_segment->set_key("l");
  AddCandidate("l", "L suggestion", suggestion_l_segment);

  Segments suggestion_lt;
  Segment* suggestion_lt_segment = suggestion_lt.add_segment();
  suggestion_lt_segment->set_key("lt");
  AddCandidate("lt", "LT suggestion", suggestion_lt_segment);

  Segments suggestion_resolved;
  Segment* suggestion_resolved_segment = suggestion_resolved.add_segment();
  suggestion_resolved_segment->set_key("っ");
  AddCandidate("っ", "resolved suggestion", suggestion_resolved_segment);

  EXPECT_CALL(*converter, StartPrediction(_, _))
      .Times(3)
      .WillOnce(DoAll(SetArgPointee<1>(suggestion_l), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(suggestion_lt), Return(true)))
      .WillOnce(DoAll(
          SetArgPointee<1>(suggestion_resolved), Return(true)));

  Segments live_lt;
  Segment* live_lt_segment = live_lt.add_segment();
  live_lt_segment->set_key("lt");
  AddCandidate("lt", "LT live", live_lt_segment);

  Segments live_lts;
  Segment* live_lts_segment = live_lts.add_segment();
  live_lts_segment->set_key("lts");
  AddCandidate("lts", "LTS live", live_lts_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(2)
      .WillOnce(DoAll(SetArgPointee<1>(live_lt), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(live_lts), Return(true)));

  commands::Command command;

  ASSERT_TRUE(SendKey("l", &session, &command));
  EXPECT_EQ(session.context().composer().GetPendingRomanInputLength(), 1);
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 1);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "L suggestion");

  command.Clear();
  ASSERT_TRUE(SendKey("t", &session, &command));
  EXPECT_EQ(session.context().composer().GetPendingRomanInputLength(), 2);
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 1);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "LT suggestion");
  const int held_id = command.output().candidate_window().candidate(0).id();

  command.Clear();
  ASSERT_TRUE(SendKey("s", &session, &command));
  EXPECT_EQ(session.context().composer().GetPendingRomanInputLength(), 3);
  EXPECT_TRUE(session_peer.live_conversion_active_());
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 1);
  EXPECT_EQ(command.output().candidate_window().candidate(0).id(), held_id);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "LT suggestion");

  command.Clear();
  ASSERT_TRUE(SendKey("u", &session, &command));
  EXPECT_EQ(session.context().composer().GetPendingRomanInputLength(), 0);
  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "っ");
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 1);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "resolved suggestion");
}

// An exact candidate-only spelling must refresh the passive suggestion even
// if its final key is part of an unresolved Roman suffix (chatgpt -> ちゃtgpt).
// Unregistered words must retain the existing pending-Roman HOLD behavior.
TEST_F(SessionTest, CandidateOnlyChatGptRefreshesPendingRomanSuggestion) {
  for (const bool enable_live : {false, true}) {
    for (const bool enable_exception : {false, true}) {
      SCOPED_TRACE(enable_live);
      SCOPED_TRACE(enable_exception);
      MockEngine engine;
      std::shared_ptr<MockConverter> backend = CreateEngineConverterMock(&engine);
      Session session(engine);
      InitSessionToPrecomposition(&session);

      config::Config config;
      config::ConfigHandler::GetDefaultConfig(&config);
      config.set_preedit_method(config::Config::ROMAN);
      config.set_auto_switch_composition_mode(false);
      config.set_shift_key_mode_switch(config::Config::OFF);
      config.set_session_keymap(config::Config::MSIME);
      config.set_use_zenz_live_correction(false);
      config.set_use_dictionary_suggest(true);
      config.set_use_live_conversion(enable_live);
      config.set_live_conversion_min_key_length(2);
      config.set_enable_english_input_exceptions(enable_exception);
      config.clear_english_input_exceptions();
      auto* rule = config.add_english_input_exceptions();
      rule->set_input("chatgpt");
      rule->set_preferred("ChatGPT");
      rule->set_behavior(
          config::Config::EnglishInputException::CANDIDATE_ONLY);
      session.SetConfig(config);

      int full_token_prediction_calls = 0;
      EXPECT_CALL(*backend, StartPrediction(_, _))
          .WillRepeatedly(Invoke(
              [&full_token_prediction_calls](const ConversionRequest& request,
                                             Segments* output) {
                output->InitForConvert(request.key());
                Segment* segment = output->mutable_conversion_segment(0);
                const bool exact =
                    request.composer().GetRawString() == "chatgpt";
                if (exact) ++full_token_prediction_calls;
                AddCandidate(request.key(),
                             exact ? "ChatGPT" : "older Japanese suggestion",
                             segment);
                return true;
              }));
      EXPECT_CALL(*backend, StartConversion(_, _))
          .WillRepeatedly(Invoke(
              [](const ConversionRequest& request, Segments* output) {
                output->InitForConvert(request.key());
                AddCandidate(request.key(), "通常日本語候補",
                             output->mutable_conversion_segment(0));
                return true;
              }));

      commands::Command command;
      for (const char key : std::string("chatgpt")) {
        command.Clear();
        ASSERT_TRUE(SendKey(std::string(1, key), &session, &command));
      }
      ASSERT_EQ(session.context().composer().GetRawString(), "chatgpt");
      ASSERT_TRUE(command.output().has_candidate_window());
      ASSERT_GT(command.output().candidate_window().candidate_size(), 0);
      if (enable_exception) {
        EXPECT_GT(full_token_prediction_calls, 0);
        EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
                  "ChatGPT");
      } else {
        EXPECT_EQ(full_token_prediction_calls, 0);
        EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
                  "older Japanese suggestion");
      }
    }
  }
}

TEST_F(SessionTest,
       PendingRomanSuggestionHoldsImmediatelyAfterResolvedPrefix) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_preedit_method(config::Config::ROMAN);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(2);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  Segments suggestion_initial;
  Segment* suggestion_initial_segment = suggestion_initial.add_segment();
  suggestion_initial_segment->set_key("あ");
  AddCandidate("あ", "initial suggestion", suggestion_initial_segment);

  Segments suggestion_resolved;
  Segment* suggestion_resolved_segment = suggestion_resolved.add_segment();
  suggestion_resolved_segment->set_key("あっ");
  AddCandidate("あっ", "resolved suggestion", suggestion_resolved_segment);

  EXPECT_CALL(*converter, StartPrediction(_, _))
      .Times(2)
      .WillOnce(DoAll(
          SetArgPointee<1>(suggestion_initial), Return(true)))
      .WillOnce(DoAll(
          SetArgPointee<1>(suggestion_resolved), Return(true)));

  Segments live_al;
  Segment* live_al_segment = live_al.add_segment();
  live_al_segment->set_key("あl");
  AddCandidate("あl", "A-L live", live_al_segment);

  Segments live_alt;
  Segment* live_alt_segment = live_alt.add_segment();
  live_alt_segment->set_key("あlt");
  AddCandidate("あlt", "A-LT live", live_alt_segment);

  Segments live_alts;
  Segment* live_alts_segment = live_alts.add_segment();
  live_alts_segment->set_key("あlts");
  AddCandidate("あlts", "A-LTS live", live_alts_segment);

  Segments live_resolved;
  Segment* live_resolved_segment = live_resolved.add_segment();
  live_resolved_segment->set_key("あっ");
  AddCandidate("あっ", "resolved live", live_resolved_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(4)
      .WillOnce(DoAll(SetArgPointee<1>(live_al), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(live_alt), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(live_alts), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(live_resolved), Return(true)));

  commands::Command command;

  ASSERT_TRUE(SendKey("a", &session, &command));
  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "あ");
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 1);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "initial suggestion");
  const int held_id = command.output().candidate_window().candidate(0).id();

  command.Clear();
  ASSERT_TRUE(SendKey("l", &session, &command));
  EXPECT_EQ(session.context().composer().GetPendingRomanInputLength(), 1);
  EXPECT_FALSE(
      session.context().composer().IsPendingRomanInputAtCompositionStart());
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate(0).id(), held_id);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "initial suggestion");

  command.Clear();
  ASSERT_TRUE(SendKey("t", &session, &command));
  EXPECT_EQ(session.context().composer().GetPendingRomanInputLength(), 2);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate(0).id(), held_id);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "initial suggestion");

  command.Clear();
  ASSERT_TRUE(SendKey("s", &session, &command));
  EXPECT_EQ(session.context().composer().GetPendingRomanInputLength(), 3);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate(0).id(), held_id);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "initial suggestion");

  command.Clear();
  ASSERT_TRUE(SendKey("u", &session, &command));
  EXPECT_EQ(session.context().composer().GetPendingRomanInputLength(), 0);
  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "あっ");
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 1);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "resolved suggestion");
}

// Live conversion reads a lone trailing "n" as ん (あ + n shows 案), so the
// suggestions are made again from あん instead of held from あ. The composer
// keeps its "n": a following vowel still makes な.
TEST_F(SessionTest, LoneTrailingNRefreshesSuggestionAsResolved) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_preedit_method(config::Config::ROMAN);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(2);
  config.set_use_zenz_live_correction(false);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  std::vector<std::string> prediction_keys;
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillRepeatedly(
          [&prediction_keys](const ConversionRequest& request,
                             Segments* segments) {
            prediction_keys.push_back(std::string(request.key()));
            segments->Clear();
            Segment* segment = segments->add_segment();
            segment->set_key(request.key());
            AddCandidate(request.key(),
                         absl::StrCat("suggestion for ", request.key()),
                         segment);
            return true;
          });
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly([](const ConversionRequest& request,
                         Segments* segments) {
        segments->Clear();
        Segment* segment = segments->add_segment();
        segment->set_key(request.key());
        AddCandidate(request.key(), absl::StrCat("live ", request.key()),
                     segment);
        return true;
      });

  commands::Command command;
  ASSERT_TRUE(SendKey("a", &session, &command));
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "suggestion for あ");

  command.Clear();
  ASSERT_TRUE(SendKey("n", &session, &command));
  // The composer still holds the unresolved "n".
  EXPECT_EQ(session.context().composer().GetPendingRomanInputLength(), 1);
  EXPECT_EQ(session.context().composer().GetQueryForPrediction(), "あ");
  ASSERT_FALSE(prediction_keys.empty());
  EXPECT_EQ(prediction_keys.back(), "あん");
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 1);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "suggestion for あん");
  EXPECT_FALSE(command.output().candidate_window().has_focused_index());

  // The list on screen is the one Tab walks.
  command.Clear();
  ASSERT_TRUE(SendKey("Tab", &session, &command));
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(GetComposition(command), "suggestion for あん");

  // A vowel after the "n" makes な, not んあ.
  command.Clear();
  ASSERT_TRUE(SendKey("Escape", &session, &command));
  command.Clear();
  ASSERT_TRUE(SendKey("Escape", &session, &command));
  command.Clear();
  ASSERT_TRUE(SendKey("a", &session, &command));
  command.Clear();
  ASSERT_TRUE(SendKey("n", &session, &command));
  command.Clear();
  ASSERT_TRUE(SendKey("a", &session, &command));
  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "あな");
  EXPECT_EQ(prediction_keys.back(), "あな");
}

// A consonant other than a lone "n" still holds the list (no flicker).
TEST_F(SessionTest, TrailingConsonantAfterNStillHoldsSuggestion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_preedit_method(config::Config::ROMAN);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(2);
  config.set_use_zenz_live_correction(false);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  std::vector<std::string> prediction_keys;
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillRepeatedly(
          [&prediction_keys](const ConversionRequest& request,
                             Segments* segments) {
            prediction_keys.push_back(std::string(request.key()));
            segments->Clear();
            Segment* segment = segments->add_segment();
            segment->set_key(request.key());
            AddCandidate(request.key(),
                         absl::StrCat("suggestion for ", request.key()),
                         segment);
            return true;
          });
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly([](const ConversionRequest& request,
                         Segments* segments) {
        segments->Clear();
        Segment* segment = segments->add_segment();
        segment->set_key(request.key());
        AddCandidate(request.key(), absl::StrCat("live ", request.key()),
                     segment);
        return true;
      });

  commands::Command command;
  ASSERT_TRUE(SendKey("a", &session, &command));
  command.Clear();
  ASSERT_TRUE(SendKey("k", &session, &command));
  EXPECT_EQ(prediction_keys.back(), "あ");
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "suggestion for あ");

  // あ + n + g: the ん is fixed and "g" is pending; the あん list is held.
  command.Clear();
  ASSERT_TRUE(SendKey("Backspace", &session, &command));
  command.Clear();
  ASSERT_TRUE(SendKey("n", &session, &command));
  const size_t count = prediction_keys.size();
  EXPECT_EQ(prediction_keys.back(), "あん");
  command.Clear();
  ASSERT_TRUE(SendKey("g", &session, &command));
  EXPECT_EQ(prediction_keys.size(), count);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "suggestion for あん");
}

TEST_F(SessionTest,
       DisplayedAmbiguousRomanResultRefreshesSuggestionAfterResolvedPrefix) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_preedit_method(config::Config::ROMAN);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(2);
  config.set_use_zenz_live_correction(false);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  auto table = std::make_shared<composer::Table>();
  table->AddRule("a", "あ", "");
  table->AddRuleWithAttributes("ms", "ます", "",
                               composer::DISPLAY_AMBIGUOUS_RESULT);
  table->AddRule("msg", "ますが", "");
  session.SetTable(table);

  Segments suggestion_a;
  Segment* segment_a = suggestion_a.add_segment();
  segment_a->set_key("あ");
  AddCandidate("あ", "A suggestion", segment_a);

  Segments suggestion_ams;
  Segment* segment_ams = suggestion_ams.add_segment();
  segment_ams->set_key("あます");
  AddCandidate("あます", "AMSU suggestion", segment_ams);

  Segments suggestion_amsg;
  Segment* segment_amsg = suggestion_amsg.add_segment();
  segment_amsg->set_key("あますが");
  AddCandidate("あますが", "AMSG suggestion", segment_amsg);

  EXPECT_CALL(*converter, StartPrediction(_, _))
      .Times(3)
      .WillOnce(DoAll(SetArgPointee<1>(suggestion_a), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(suggestion_ams), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(suggestion_amsg), Return(true)));

  Segments live_am;
  Segment* live_am_segment = live_am.add_segment();
  live_am_segment->set_key("あm");
  AddCandidate("あm", "AM live", live_am_segment);

  Segments live_ams;
  Segment* live_ams_segment = live_ams.add_segment();
  live_ams_segment->set_key("あます");
  AddCandidate("あます", "AMSU live", live_ams_segment);

  Segments live_amsg;
  Segment* live_amsg_segment = live_amsg.add_segment();
  live_amsg_segment->set_key("あますが");
  AddCandidate("あますが", "AMSG live", live_amsg_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(3)
      .WillOnce(DoAll(SetArgPointee<1>(live_am), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(live_ams), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(live_amsg), Return(true)));

  commands::Command command;
  ASSERT_TRUE(SendKey("a", &session, &command));
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "A suggestion");

  command.Clear();
  ASSERT_TRUE(SendKey("m", &session, &command));
  EXPECT_EQ(session.context().composer().GetQueryForPrediction(), "あ");
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "A suggestion");

  command.Clear();
  ASSERT_TRUE(SendKey("s", &session, &command));
  EXPECT_EQ(session.context().composer().GetPendingRomanInputLength(), 2);
  EXPECT_EQ(session.context().composer().GetQueryForPrediction(), "あます");
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "AMSU suggestion");

  command.Clear();
  ASSERT_TRUE(SendKey("g", &session, &command));
  EXPECT_EQ(session.context().composer().GetPendingRomanInputLength(), 0);
  EXPECT_EQ(session.context().composer().GetQueryForPrediction(), "あますが");
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "AMSG suggestion");
}

TEST_F(SessionTest,
       DisplayedAmbiguousRomanResultRefreshesBeyondTwoPendingLetters) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_preedit_method(config::Config::ROMAN);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(2);
  config.set_use_zenz_live_correction(false);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  auto table = std::make_shared<composer::Table>();
  table->AddRuleWithAttributes("ms", "ます", "",
                               composer::DISPLAY_AMBIGUOUS_RESULT);
  table->AddRuleWithAttributes("msn", "ません", "",
                               composer::DISPLAY_AMBIGUOUS_RESULT);
  table->AddRule("msna", "ますな", "");
  session.SetTable(table);

  Segments suggestion_m;
  Segment* segment_m = suggestion_m.add_segment();
  segment_m->set_key("m");
  AddCandidate("m", "M suggestion", segment_m);

  Segments suggestion_ms;
  Segment* segment_ms = suggestion_ms.add_segment();
  segment_ms->set_key("ます");
  AddCandidate("ます", "MS suggestion", segment_ms);

  Segments suggestion_msn;
  Segment* segment_msn = suggestion_msn.add_segment();
  segment_msn->set_key("ません");
  AddCandidate("ません", "MSN suggestion", segment_msn);

  EXPECT_CALL(*converter, StartPrediction(_, _))
      .Times(3)
      .WillOnce(DoAll(SetArgPointee<1>(suggestion_m), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(suggestion_ms), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(suggestion_msn), Return(true)));

  Segments live_ms;
  Segment* live_ms_segment = live_ms.add_segment();
  live_ms_segment->set_key("ます");
  AddCandidate("ます", "MS live", live_ms_segment);

  Segments live_msn;
  Segment* live_msn_segment = live_msn.add_segment();
  live_msn_segment->set_key("ません");
  AddCandidate("ません", "MSN live", live_msn_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(2)
      .WillOnce(DoAll(SetArgPointee<1>(live_ms), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(live_msn), Return(true)));

  commands::Command command;
  ASSERT_TRUE(SendKey("m", &session, &command));
  EXPECT_EQ(session.context().composer().GetPendingRomanInputLength(), 1);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "M suggestion");

  command.Clear();
  ASSERT_TRUE(SendKey("s", &session, &command));
  EXPECT_EQ(session.context().composer().GetPendingRomanInputLength(), 2);
  EXPECT_EQ(session.context().composer().GetQueryForPrediction(), "ます");
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "MS suggestion");

  command.Clear();
  ASSERT_TRUE(SendKey("n", &session, &command));
  EXPECT_EQ(session.context().composer().GetPendingRomanInputLength(), 3);
  EXPECT_EQ(session.context().composer().GetQueryForPrediction(), "ません");
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "MSN suggestion");
}

TEST_F(SessionTest,
       HeldPendingRomanSuggestionUsesExactDisplayedSuggestionContext) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_preedit_method(config::Config::ROMAN);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(2);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  Segments suggestion_l;
  Segment* suggestion_l_segment = suggestion_l.add_segment();
  suggestion_l_segment->set_key("l");
  AddCandidate("l", "L suggestion", suggestion_l_segment);

  Segments suggestion_lt;
  Segment* suggestion_lt_segment = suggestion_lt.add_segment();
  suggestion_lt_segment->set_key("lt");
  AddCandidate("lt", "LT held suggestion", suggestion_lt_segment);

  EXPECT_CALL(*converter, StartPrediction(_, _))
      .Times(2)
      .WillOnce(DoAll(SetArgPointee<1>(suggestion_l), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(suggestion_lt), Return(true)));

  Segments live_lt;
  Segment* live_lt_segment = live_lt.add_segment();
  live_lt_segment->set_key("lt");
  AddCandidate("lt", "LT live", live_lt_segment);

  Segments live_lts;
  Segment* live_lts_segment = live_lts.add_segment();
  live_lts_segment->set_key("lts");
  AddCandidate("lts", "LTS live", live_lts_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(2)
      .WillOnce(DoAll(SetArgPointee<1>(live_lt), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(live_lts), Return(true)));

  commands::Command command;
  ASSERT_TRUE(SendKey("l", &session, &command));

  command.Clear();
  ASSERT_TRUE(SendKey("t", &session, &command));

  command.Clear();
  ASSERT_TRUE(SendKey("s", &session, &command));
  ASSERT_EQ(session.context().composer().GetPendingRomanInputLength(), 3);
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 1);
  ASSERT_TRUE(command.output().candidate_window().candidate(0).has_id());
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "LT held suggestion");
  const int suggestion_id =
      command.output().candidate_window().candidate(0).id();

  Mock::VerifyAndClearExpectations(converter.get());

  EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _))
      .WillOnce(Return(true));
  Segments empty_segments;
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(SetArgPointee<1>(empty_segments));

  command.Clear();
  SetSendCommandCommand(commands::SessionCommand::SUBMIT_CANDIDATE, &command);
  command.mutable_input()->mutable_command()->set_id(suggestion_id);

  EXPECT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT("LT held suggestion", command);
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  EXPECT_FALSE(session_peer.live_conversion_active_());
}

TEST_F(SessionTest, PendingRomanRefreshesStaleRawAsciiRescue) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_dictionary_suggest(true);
  config.set_shift_key_mode_switch(config::Config::ASCII_INPUT_MODE);
  session.SetConfig(config);

  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillRepeatedly(Invoke([](const ConversionRequest& request,
                                Segments* output) {
        output->InitForConvert(request.key());
        Segment* segment = output->mutable_conversion_segment(0);
        AddCandidate(request.key(), request.composer().GetRawString(),
                     segment);
        return true;
      }));

  commands::Command command;
  ASSERT_TRUE(SendKey("A", &session, &command));
  ASSERT_TRUE(SendKey("I", &session, &command));
  ASSERT_TRUE(SendKey("d", &session, &command));
  ASSERT_TRUE(SendKey("e", &session, &command));
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "AIde");

  command.Clear();
  ASSERT_TRUE(SendKey("v", &session, &command));
  EXPECT_EQ(session.context().composer().GetRawString(), "AIdev");
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "AIdev");
}

TEST_F(SessionTest,
       ShiftAsciiTemporaryModeRefreshesSuggestionForEveryCharacter) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_preedit_method(config::Config::ROMAN);
  config.set_use_live_conversion(false);
  config.set_shift_key_mode_switch(config::Config::ASCII_INPUT_MODE);
  session.SetConfig(config);

  // Regression for pending-Roman HOLD classification:
  // Shift+G enters temporary HALF_ASCII mode.  The following lower-case keys
  // remain ASCII input and must not be classified from CharChunk::pending_.
  // In particular, "Goo" must not start HOLD merely because raw length is 3.
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .Times(6)
      .WillRepeatedly(Return(false));

  commands::Command command;
  ASSERT_TRUE(SendKey("G", &session, &command));
  EXPECT_EQ(session.context().composer().GetInputMode(),
            transliteration::HALF_ASCII);
  EXPECT_EQ(session.context().composer().GetRawString(), "G");

  command.Clear();
  ASSERT_TRUE(SendKey("o", &session, &command));
  EXPECT_EQ(session.context().composer().GetInputMode(),
            transliteration::HALF_ASCII);
  EXPECT_EQ(session.context().composer().GetRawString(), "Go");

  command.Clear();
  ASSERT_TRUE(SendKey("o", &session, &command));
  EXPECT_EQ(session.context().composer().GetInputMode(),
            transliteration::HALF_ASCII);
  EXPECT_EQ(session.context().composer().GetRawString(), "Goo");

  command.Clear();
  ASSERT_TRUE(SendKey("g", &session, &command));
  EXPECT_EQ(session.context().composer().GetRawString(), "Goog");

  command.Clear();
  ASSERT_TRUE(SendKey("l", &session, &command));
  EXPECT_EQ(session.context().composer().GetRawString(), "Googl");

  command.Clear();
  ASSERT_TRUE(SendKey("e", &session, &command));
  EXPECT_EQ(session.context().composer().GetRawString(), "Google");

  Mock::VerifyAndClearExpectations(converter.get());
}

TEST_F(SessionTest,
       HeldPendingRomanDownFocusesOrdinarySuggestionWithoutPrediction) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_preedit_method(config::Config::ROMAN);
  config.set_use_live_conversion(false);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  Segments suggestion_initial;
  Segment* suggestion_segment = suggestion_initial.add_segment();
  suggestion_segment->set_key("あ");
  AddCandidate("あ", "held first", suggestion_segment);
  AddCandidate("あ", "held second", suggestion_segment);

  EXPECT_CALL(*converter, StartPrediction(_, _))
      .Times(1)
      .WillOnce(DoAll(
          SetArgPointee<1>(suggestion_initial), Return(true)));

  commands::Command command;
  ASSERT_TRUE(SendKey("a", &session, &command));
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 2);

  command.Clear();
  ASSERT_TRUE(SendKey("l", &session, &command));
  ASSERT_EQ(session.context().composer().GetPendingRomanInputLength(), 1);
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 2);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "held first");
  EXPECT_EQ(command.output().candidate_window().candidate(1).value(),
            "held second");

  Mock::VerifyAndClearExpectations(converter.get());

  EXPECT_CALL(*converter, StartPrediction(_, _)).Times(0);
  EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .Times(0);
  EXPECT_CALL(*converter, PrependCandidates(_, _, _)).Times(0);
  EXPECT_CALL(*converter, FocusSegmentValue(_, 0, _))
      .Times(2)
      .WillRepeatedly(Return(true));

  command.Clear();
  EXPECT_TRUE(SendSpecialKey(commands::KeyEvent::DOWN, &session, &command));

  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().category(),
            commands::PREDICTION);
  ASSERT_TRUE(command.output().candidate_window().has_focused_index());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 2);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "held first");
  EXPECT_EQ(command.output().candidate_window().candidate(1).value(),
            "held second");
  EXPECT_PREEDIT("held first", command);

  command.Clear();
  EXPECT_TRUE(SendSpecialKey(commands::KeyEvent::DOWN, &session, &command));

  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_TRUE(command.output().candidate_window().has_focused_index());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 1);
  EXPECT_PREEDIT("held second", command);

  Mock::VerifyAndClearExpectations(converter.get());
}

TEST_F(SessionTest,
       HeldPendingRomanTabFocusesDisplayedSuggestionWithoutPrediction) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_preedit_method(config::Config::ROMAN);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(2);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  Segments suggestion_initial;
  Segment* suggestion_segment = suggestion_initial.add_segment();
  suggestion_segment->set_key("あ");
  AddCandidate("あ", "held first", suggestion_segment);
  AddCandidate("あ", "held second", suggestion_segment);

  EXPECT_CALL(*converter, StartPrediction(_, _))
      .Times(1)
      .WillOnce(DoAll(
          SetArgPointee<1>(suggestion_initial), Return(true)));

  Segments live_al;
  Segment* live_al_segment = live_al.add_segment();
  live_al_segment->set_key("あl");
  AddCandidate("あl", "A-L live", live_al_segment);

  Segments live_alt;
  Segment* live_alt_segment = live_alt.add_segment();
  live_alt_segment->set_key("あlt");
  AddCandidate("あlt", "A-LT live", live_alt_segment);

  Segments live_alts;
  Segment* live_alts_segment = live_alts.add_segment();
  live_alts_segment->set_key("あlts");
  AddCandidate("あlts", "A-LTS live", live_alts_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(3)
      .WillOnce(DoAll(SetArgPointee<1>(live_al), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(live_alt), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(live_alts), Return(true)));

  commands::Command command;
  ASSERT_TRUE(SendKey("a", &session, &command));

  command.Clear();
  ASSERT_TRUE(SendKey("l", &session, &command));

  command.Clear();
  ASSERT_TRUE(SendKey("t", &session, &command));

  command.Clear();
  ASSERT_TRUE(SendKey("s", &session, &command));

  ASSERT_EQ(session.context().composer().GetPendingRomanInputLength(), 3);
  ASSERT_TRUE(session_peer.live_conversion_active_());
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 2);
  EXPECT_FALSE(command.output().candidate_window().has_focused_index());
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "held first");
  EXPECT_EQ(command.output().candidate_window().candidate(1).value(),
            "held second");

  Mock::VerifyAndClearExpectations(converter.get());

  EXPECT_CALL(*converter, StartPrediction(_, _)).Times(0);
  EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .Times(0);
  EXPECT_CALL(*converter, PrependCandidates(_, _, _)).Times(0);
  EXPECT_CALL(*converter, FocusSegmentValue(_, 0, _))
      .Times(2)
      .WillRepeatedly(Return(true));

  // Tab goes into the displayed suggestion with live conversion (↓ opens
  // the conversion candidates); ↓ then moves in it.
  command.Clear();
  EXPECT_TRUE(SendKey("Tab", &session, &command));

  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_FALSE(session_peer.live_conversion_active_());
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().category(),
            commands::PREDICTION);
  ASSERT_TRUE(command.output().candidate_window().has_focused_index());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 2);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
            "held first");
  EXPECT_EQ(command.output().candidate_window().candidate(1).value(),
            "held second");
  EXPECT_PREEDIT("held first", command);

  command.Clear();
  EXPECT_TRUE(SendSpecialKey(commands::KeyEvent::DOWN, &session, &command));

  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_TRUE(command.output().candidate_window().has_focused_index());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 1);
  EXPECT_PREEDIT("held second", command);

  Mock::VerifyAndClearExpectations(converter.get());
}

TEST_F(SessionTest,
       LiveConversionPassiveSuggestionSubmitUsesDisplayedSuggestionContext) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("あ");
  AddCandidate("あ", "亜", live_segment);
  AddCandidate("あ", "阿", live_segment);

  Segments suggestion_segments;
  Segment* suggestion_segment = suggestion_segments.add_segment();
  suggestion_segment->set_key("あ");
  AddCandidate("あ", "ありがとう", suggestion_segment);
  AddCandidate("あ", "ありがたい", suggestion_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(suggestion_segments), Return(true)));

  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);

  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  ASSERT_TRUE(session_peer.live_conversion_active_());
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_EQ(command.output().candidate_window().category(),
            commands::SUGGESTION);
  ASSERT_FALSE(command.output().candidate_window().has_focused_index());
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 2);
  ASSERT_TRUE(command.output().candidate_window().candidate(1).has_id());
  EXPECT_EQ(command.output().candidate_window().candidate(1).value(),
            "ありがたい");

  const int suggestion_id =
      command.output().candidate_window().candidate(1).id();

  Mock::VerifyAndClearExpectations(converter.get());

  EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _))
      .WillOnce(Return(true));
  Segments empty_segments;
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(SetArgPointee<1>(empty_segments));

  command.Clear();
  SetSendCommandCommand(commands::SessionCommand::SUBMIT_CANDIDATE, &command);
  command.mutable_input()->mutable_command()->set_id(suggestion_id);

  EXPECT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT("ありがたい", command);
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  EXPECT_FALSE(session_peer.live_conversion_active_());
}

TEST_F(SessionTest,
       ShiftedAsciiRevertSuppressesPassiveSuggestionWhenDictionarySuggestOff) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_dictionary_suggest(false);
  config.set_shift_key_mode_switch(config::Config::ASCII_INPUT_MODE);
  session.SetConfig(config);

  commands::Command command;
  ASSERT_TRUE(SendKey("A", &session, &command));
  ASSERT_TRUE(SendKey("A", &session, &command));
  ASSERT_TRUE(SendKey("a", &session, &command));
  ASSERT_TRUE(session.context()
                  .composer()
                  .is_in_shifted_ascii_revert_context());

  commands::Input input;
  input.set_type(commands::Input::SEND_KEY);
  commands::Output output;

  EXPECT_CALL(*converter, StartPrediction(_, _)).Times(0);

  session_peer.live_conversion_suggestion_context_() =
      std::make_unique<ImeContext>(*session_peer.context_());
  EXPECT_FALSE(session_peer.Suggest(input));
  EXPECT_FALSE(output.has_candidate_window());
  EXPECT_EQ(
      session_peer.live_conversion_suggestion_context_().get(),
      nullptr);

  session_peer.live_conversion_suggestion_context_() =
      std::make_unique<ImeContext>(*session_peer.context_());
  EXPECT_FALSE(session_peer.AttachLiveConversionSuggestionCandidateWindow(
      input, &output));
  EXPECT_FALSE(output.has_candidate_window());
  EXPECT_EQ(
      session_peer.live_conversion_suggestion_context_().get(),
      nullptr);

  commands::CandidateWindow& cached_window =
      session_peer.live_conversion_suggestion_candidate_window_();
  cached_window.set_category(commands::SUGGESTION);
  cached_window.add_candidate()->set_value("AAa");
  session_peer.live_conversion_suggestion_context_() =
      std::make_unique<ImeContext>(*session_peer.context_());

  EXPECT_FALSE(session_peer.AttachCachedLiveConversionSuggestionCandidateWindow(
      &output));
  EXPECT_FALSE(output.has_candidate_window());
  EXPECT_EQ(
      session_peer.live_conversion_suggestion_context_().get(),
      nullptr);
  EXPECT_EQ(session_peer.live_conversion_suggestion_candidate_window_()
                .candidate_size(),
            0);
}

TEST_F(
    SessionTest,
    ShiftedAsciiRevertSuppressesSuggestionInMaybeStartLiveConversion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_dictionary_suggest(false);
  config.set_shift_key_mode_switch(config::Config::ASCII_INPUT_MODE);
  session.SetConfig(config);

  commands::Command command;
  ASSERT_TRUE(SendKey("A", &session, &command));
  ASSERT_TRUE(SendKey("I", &session, &command));
  ASSERT_TRUE(SendKey("d", &session, &command));
  ASSERT_TRUE(SendKey("e", &session, &command));
  ASSERT_EQ(session.context().state(), ImeContext::COMPOSITION);

  const std::string raw = session.context().composer().GetRawString();
  const std::string preedit =
      session.context().composer().GetStringForPreedit();
  ASSERT_EQ(raw, "AIde");
  ASSERT_NE(preedit, raw);

  // Re-applying the config clears the transient Composer latch.  This verifies
  // that the raw/preedit shape guard also suppresses a cached suggestion,
  // which covers cases such as AInara and editing/backspace paths where the
  // original input-path latch is no longer reliable.
  config.set_use_live_conversion(true);
  session.SetConfig(config);
  ASSERT_FALSE(
      session.context().composer().is_in_shifted_ascii_revert_context());

  commands::CandidateWindow& cached_window =
      session_peer.live_conversion_suggestion_candidate_window_();
  cached_window.set_category(commands::SUGGESTION);
  cached_window.add_candidate()->set_value(raw);

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key(session.context().composer().GetQueryForConversion());
  AddCandidate(session.context().composer().GetQueryForConversion(), preedit,
               live_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));
  EXPECT_CALL(*converter, StartPrediction(_, _)).Times(0);

  command.Clear();
  ASSERT_TRUE(session_peer.MaybeStartLiveConversion(&command));

  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_TRUE(command.output().live_conversion());
  EXPECT_FALSE(command.output().has_candidate_window());
  EXPECT_EQ(session_peer.live_conversion_suggestion_candidate_window_()
                .candidate_size(),
            0);
}

TEST_F(SessionTest, TabDuringLiveConversionFocusesPredictionCandidates) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("あ");
  AddCandidate("あ", "亜", live_segment);
  AddCandidate("あ", "阿", live_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));

  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);

  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  ASSERT_TRUE(session_peer.live_conversion_active_());
  ASSERT_TRUE(command.output().live_conversion());
  ASSERT_TRUE(EnsurePreedit("亜", command));
  Mock::VerifyAndClearExpectations(converter.get());

  Segments prediction_segments;
  Segment* prediction_segment = prediction_segments.add_segment();
  prediction_segment->set_key("あ");
  AddCandidate("あ", "ありがとう", prediction_segment);
  AddCandidate("あ", "ありがたい", prediction_segment);

  EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<2>(prediction_segments), Return(true)));

  command.Clear();
  EXPECT_TRUE(SendSpecialKey(commands::KeyEvent::TAB, &session, &command));

  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_FALSE(session_peer.live_conversion_active_());
  EXPECT_FALSE(command.output().live_conversion());
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_TRUE(command.output().candidate_window().has_focused_index());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
  EXPECT_PREEDIT("ありがとう", command);
}

TEST_F(SessionTest, TabWithoutPredictionKeepsTheLiveConversionText) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("あ");
  AddCandidate("あ", "亜", live_segment);
  AddCandidate("あ", "阿", live_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));

  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);
  ASSERT_TRUE(session_peer.live_conversion_active_());
  ASSERT_TRUE(EnsurePreedit("亜", command));
  Mock::VerifyAndClearExpectations(converter.get());

  EXPECT_CALL(*converter, StartPrediction(_, _)).WillRepeatedly(Return(false));
  EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .WillRepeatedly(Return(false));

  command.Clear();
  EXPECT_TRUE(SendSpecialKey(commands::KeyEvent::TAB, &session, &command));

  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_TRUE(session_peer.live_conversion_active_());
  EXPECT_TRUE(command.output().live_conversion());
  EXPECT_PREEDIT("亜", command);
}

TEST_F(SessionTest,
       TabDuringLiveConversionClearsStalePreviousSuggestionsBeforePrediction) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  // Build the current composition "ふる" without keeping any real suggestions.
  EXPECT_CALL(*converter, StartPrediction(_, _)).WillRepeatedly(Return(false));

  commands::Command command;
  InsertCharacterString("ふる", "fr", &session, &command);
  ASSERT_TRUE(EnsurePreedit("ふる", command));
  Mock::VerifyAndClearExpectations(converter.get());

  // Simulate a stale real-converter previous_suggestions_ entry for the older
  // prefix "ふ".  This models the bug where Tab after seeing a passive
  // live-conversion suggestion for "ふる" could still enter prediction with
  // candidates originating from "ふ".
  Segments stale_suggestion_segments;
  Segment* stale_suggestion_segment = stale_suggestion_segments.add_segment();
  stale_suggestion_segment->set_key("ふ");
  AddCandidate("ふ", "ふ候補", stale_suggestion_segment);

  EXPECT_CALL(*converter, StartPrediction(_, _))
      .Times(1)
      .WillOnce(
          DoAll(SetArgPointee<1>(stale_suggestion_segments), Return(true)));

  ASSERT_TRUE(session_peer.context_()->mutable_converter()->Suggest(
      session_peer.context_()->composer(), commands::Context::default_instance()));
  Mock::VerifyAndClearExpectations(converter.get());

  // Enter live-conversion state for the current full composition "ふる" while
  // the real converter still has the stale previous_suggestions_ above.
  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("ふる");
  AddCandidate("ふる", "フル", live_segment);
  AddCandidate("ふる", "振る", live_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));

  ASSERT_TRUE(session_peer.context_()->mutable_converter()->Convert(
      session_peer.context_()->composer()));
  session_peer.context_()->set_state(ImeContext::CONVERSION);
  session_peer.live_conversion_active_() = true;
  session_peer.live_conversion_key_() = "ふる";
  session_peer.live_conversion_preedit_() = "ふる";
  session_peer.live_conversion_value_() = "フル";
  Mock::VerifyAndClearExpectations(converter.get());

  Segments prediction_segments;
  Segment* prediction_segment = prediction_segments.add_segment();
  prediction_segment->set_key("ふる");
  AddCandidate("ふる", "フルサイズ", prediction_segment);
  AddCandidate("ふる", "フルーツ", prediction_segment);

  EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .Times(1)
      .WillOnce([&prediction_segments](
                    const ConversionRequest& request,
                    const Segment& previous_segment, Segments* segments) {
        EXPECT_EQ(previous_segment.candidates_size(), 0);
        EXPECT_EQ(previous_segment.meta_candidates_size(), 0);
        *segments = prediction_segments;
        return true;
      });

  command.Clear();
  EXPECT_TRUE(SendSpecialKey(commands::KeyEvent::TAB, &session, &command));

  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_FALSE(session_peer.live_conversion_active_());
  EXPECT_FALSE(command.output().live_conversion());
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_TRUE(command.output().candidate_window().has_focused_index());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
  EXPECT_PREEDIT("フルサイズ", command);
}

TEST_F(SessionTest, SpaceDuringLiveConversionKeepsNormalCandidateNavigation) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("あ");
  AddCandidate("あ", "亜", live_segment);
  AddCandidate("あ", "阿", live_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));

  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);

  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  ASSERT_TRUE(session_peer.live_conversion_active_());
  ASSERT_TRUE(command.output().live_conversion());
  ASSERT_TRUE(EnsurePreedit("亜", command));
  Mock::VerifyAndClearExpectations(converter.get());

  EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .Times(0);

  // The first Space opens the list with the text on screen chosen.
  command.Clear();
  EXPECT_TRUE(SendSpecialKey(commands::KeyEvent::SPACE, &session, &command));

  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_FALSE(session_peer.live_conversion_active_());
  EXPECT_FALSE(command.output().live_conversion());
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_TRUE(command.output().candidate_window().has_focused_index());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
  EXPECT_PREEDIT("亜", command);

  // The next Space goes down the list.
  command.Clear();
  EXPECT_TRUE(SendSpecialKey(commands::KeyEvent::SPACE, &session, &command));
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 1);
  EXPECT_PREEDIT("阿", command);
}

TEST_F(SessionTest, DownDuringLiveConversionOpensConversionCandidates) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("あ");
  AddCandidate("あ", "亜", live_segment);
  AddCandidate("あ", "阿", live_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));

  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);

  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  ASSERT_TRUE(session_peer.live_conversion_active_());
  ASSERT_TRUE(command.output().live_conversion());
  ASSERT_TRUE(EnsurePreedit("亜", command));
  Mock::VerifyAndClearExpectations(converter.get());

  // ↓ opens the conversion candidates, as Space does, with the text on
  // screen chosen: predictions are entered with Tab only.
  EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .Times(0);
  command.Clear();
  EXPECT_TRUE(SendSpecialKey(commands::KeyEvent::DOWN, &session, &command));

  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_FALSE(session_peer.live_conversion_active_());
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().category(),
            commands::CONVERSION);
  ASSERT_TRUE(command.output().candidate_window().has_focused_index());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
  EXPECT_PREEDIT("亜", command);

  // The next ↓ goes down the list.
  command.Clear();
  EXPECT_TRUE(SendSpecialKey(commands::KeyEvent::DOWN, &session, &command));
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 1);
  EXPECT_PREEDIT("阿", command);
}

TEST_F(SessionTest, ZenzLiveCorrectionStartsAtOnce) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(2);
  config.set_use_zenz_live_correction(true);
  config.set_zenz_live_correction_min_key_length(2);
  session.SetConfig(config);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("あい");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->key = "あい";
  candidate->content_key = "あい";
  candidate->value = "愛";

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  commands::Command command;
  InsertCharacterString("あい", "ai", &session, &command);

  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_TRUE(command.output().live_conversion());
  // Mozc's text is not shown before Zenz has checked it: the reading as
  // typed stays meanwhile.
  EXPECT_TRUE(command.output().live_conversion_pending());
  EXPECT_TRUE(command.output().zenz_live_correction_pending());
  EXPECT_TRUE(EnsurePreedit("あい", command));

  ASSERT_TRUE(command.output().has_callback());
  ASSERT_TRUE(command.output().callback().has_session_command());
  EXPECT_EQ(command.output().callback().session_command().type(),
            commands::SessionCommand::APPLY_ZENZ_LIVE_CORRECTION);
  // kZenzLiveCorrectionDelayMsec in session.cc: no wait.
  EXPECT_EQ(command.output().callback().delay_millisec(), 0);
}

TEST_F(SessionTest,
       ZenzPendingDisplayKeepsSafeCommonMozcSegmentPrefix) {
  MockEngine engine;
  CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterString("きょうはてんきがよく", "abcdefghij", &session, &command);
  ASSERT_EQ(session.context().state(), ImeContext::COMPOSITION);
  ASSERT_EQ(session.context().composer().GetQueryForConversion(),
            "きょうはてんきがよく");
  ASSERT_EQ(session.context().composer().GetStringForPreedit(),
            "きょうはてんきがよく");

  // The last Mozc segment differs from the visible Zenz surface, while the
  // first two segments are identical.
  session_peer.live_conversion_key_() = "きょうはてんきがいい";
  session_peer.live_conversion_preedit_() = "きょうはてんきがいい";
  session_peer.live_conversion_value_() = "今日は天気が良い";

  commands::Preedit& live_preedit =
      session_peer.live_conversion_preedit_output_();
  live_preedit.Clear();

  commands::Preedit::Segment* segment = live_preedit.add_segment();
  segment->set_key("きょうは");
  segment->set_value("今日は");
  segment->set_value_length(Util::CharsLen("今日は"));

  segment = live_preedit.add_segment();
  segment->set_key("てんきが");
  segment->set_value("天気が");
  segment->set_value_length(Util::CharsLen("天気が"));

  segment = live_preedit.add_segment();
  segment->set_key("いい");
  segment->set_value("良い");
  segment->set_value_length(Util::CharsLen("良い"));

  auto& visible = session_peer.pending_live_conversion_presentation_();
  visible.emplace();
  visible->key = "きょうはてんきがいい";
  visible->raw_preedit = "きょうはてんきがいい";
  visible->value = "今日は天気がいい";
  commands::Preedit::Segment* visible_segment =
      visible->preedit_output.add_segment();
  visible_segment->set_key("きょうはてんきがいい");
  visible_segment->set_value("今日は天気がいい");
  visible_segment->set_value_length(Util::CharsLen("今日は天気がいい"));

  command.Clear();
  ASSERT_TRUE(session_peer.OutputPendingLiveConversion(&command));

  // Do not drop the entire composition to hiragana merely because the changed
  // suffix invalidated the full Zenz snapshot. Keep the two complete converter
  // segments that are provably shared by Mozc and Zenz, and expose only the
  // changed suffix as composition text.
  EXPECT_PREEDIT("今日は天気がよく", command);
  ASSERT_TRUE(command.output().has_preedit());
  ASSERT_EQ(command.output().preedit().segment_size(), 3);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "今日は");
  EXPECT_EQ(command.output().preedit().segment(1).value(), "天気が");
  EXPECT_EQ(command.output().preedit().segment(2).value(), "よく");
  EXPECT_EQ(command.output().preedit().segment(2).annotation(),
            commands::Preedit::Segment::UNDERLINE);
}

TEST_F(SessionTest,
       ZenzPendingDisplayNeverSplitsMozcSegmentForTextPrefix) {
  MockEngine engine;
  CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterString("きょうも", "abcd", &session, &command);
  ASSERT_EQ(session.context().state(), ImeContext::COMPOSITION);

  session_peer.live_conversion_key_() = "きょうは";
  session_peer.live_conversion_preedit_() = "きょうは";
  session_peer.live_conversion_value_() = "今日は";

  commands::Preedit& live_preedit =
      session_peer.live_conversion_preedit_output_();
  live_preedit.Clear();
  commands::Preedit::Segment* segment = live_preedit.add_segment();
  segment->set_key("きょうは");
  segment->set_value("今日は");
  segment->set_value_length(Util::CharsLen("今日は"));

  auto& visible = session_peer.pending_live_conversion_presentation_();
  visible.emplace();
  visible->key = "きょうは";
  visible->raw_preedit = "きょうは";
  visible->value = "今日わ";
  commands::Preedit::Segment* visible_segment =
      visible->preedit_output.add_segment();
  visible_segment->set_key("きょうは");
  visible_segment->set_value("今日わ");
  visible_segment->set_value_length(Util::CharsLen("今日わ"));

  command.Clear();

  // "今日" is a character-level common prefix, but the only Mozc segment is
  // "今日は". Since that whole segment is not shared with Zenz, there is no
  // safe reading/value boundary to preserve.
  EXPECT_FALSE(session_peer.OutputPendingLiveConversion(&command));
}

TEST_F(SessionTest,
       ZenzBuildsStablePresentationSpansFromVisibleMozcBoundaries) {
  MockEngine engine;
  CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  session_peer.live_conversion_key_() = "かれのいうこt";
  session_peer.live_conversion_preedit_() = "かれのいうこt";
  session_peer.live_conversion_value_() = "彼の言う小ｔ";

  commands::Preedit& live_preedit =
      session_peer.live_conversion_preedit_output_();
  live_preedit.Clear();

  commands::Preedit::Segment* segment = live_preedit.add_segment();
  segment->set_key("かれの");
  segment->set_value("彼の");
  segment->set_value_length(Util::CharsLen("彼の"));

  segment = live_preedit.add_segment();
  segment->set_key("いう");
  segment->set_value("言う");
  segment->set_value_length(Util::CharsLen("言う"));

  segment = live_preedit.add_segment();
  segment->set_key("こt");
  segment->set_value("小ｔ");
  segment->set_value_length(Util::CharsLen("小ｔ"));

  const auto spans =
      session_peer.BuildStablePresentationSpans("彼の言う小ｔ");
  ASSERT_EQ(spans.size(), 3);
  EXPECT_EQ(spans[0].key, "かれの");
  EXPECT_EQ(spans[0].value, "彼の");
  EXPECT_EQ(spans[1].key, "いう");
  EXPECT_EQ(spans[1].value, "言う");
  EXPECT_EQ(spans[2].key, "こt");
  EXPECT_EQ(spans[2].value, "小ｔ");
}

TEST_F(SessionTest,
       ZenzStableSpansSurviveLaterVisibleMozcCoarsening) {
  MockEngine engine;
  CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  // Earlier, finer Mozc segmentation already proved these two boundaries.
  session_peer.live_conversion_key_() = "かれのいう";
  session_peer.live_conversion_preedit_() = "かれのいう";
  session_peer.live_conversion_value_() = "彼の言う";

  commands::Preedit& live_preedit =
      session_peer.live_conversion_preedit_output_();
  live_preedit.Clear();
  commands::Preedit::Segment* segment = live_preedit.add_segment();
  segment->set_key("かれの");
  segment->set_value("彼の");
  segment->set_value_length(Util::CharsLen("彼の"));
  segment = live_preedit.add_segment();
  segment->set_key("いう");
  segment->set_value("言う");
  segment->set_value_length(Util::CharsLen("言う"));

  const auto previous_spans =
      session_peer.BuildStablePresentationSpans("彼の言う");
  ASSERT_EQ(previous_spans.size(), 2);

  // A later round coarsens the second Mozc segment to "いうこ".  The old
  // [いう -> 言う] span is still valid in both the reading and the visible Zenz
  // value, so it must survive rather than being replaced by the coarser segment.
  session_peer.live_conversion_key_() = "かれのいうこ";
  session_peer.live_conversion_preedit_() = "かれのいうこ";
  session_peer.live_conversion_value_() = "彼の言う子";
  live_preedit.Clear();
  segment = live_preedit.add_segment();
  segment->set_key("かれの");
  segment->set_value("彼の");
  segment->set_value_length(Util::CharsLen("彼の"));
  segment = live_preedit.add_segment();
  segment->set_key("いうこ");
  segment->set_value("言う子");
  segment->set_value_length(Util::CharsLen("言う子"));

  const auto merged = session_peer.MergeStablePresentationSpans(
      "彼の言う子", previous_spans);
  ASSERT_EQ(merged.size(), 2);
  EXPECT_EQ(merged[0].key, "かれの");
  EXPECT_EQ(merged[0].value, "彼の");
  EXPECT_EQ(merged[1].key, "いう");
  EXPECT_EQ(merged[1].value, "言う");
}

TEST_F(SessionTest,
       ZenzStableSpanMayCrossLaterMozcBoundary) {
  MockEngine engine;
  CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  // The earlier Mozc result proved one coarse but useful stable span.
  session_peer.live_conversion_key_() = "かれのいう";
  session_peer.live_conversion_preedit_() = "かれのいう";
  session_peer.live_conversion_value_() = "彼の言う";
  commands::Preedit& live_preedit =
      session_peer.live_conversion_preedit_output_();
  live_preedit.Clear();
  commands::Preedit::Segment* segment = live_preedit.add_segment();
  segment->set_key("かれのいう");
  segment->set_value("彼の言う");
  segment->set_value_length(Util::CharsLen("彼の言う"));

  const auto previous_spans =
      session_peer.BuildStablePresentationSpans("彼の言う");
  ASSERT_EQ(previous_spans.size(), 1);
  EXPECT_EQ(previous_spans[0].key, "かれのいう");
  EXPECT_EQ(previous_spans[0].value, "彼の言う");

  // A later Mozc result moves a segment boundary into that old span.  Stable
  // presentation is based on the already-proven reading/value pair, not on the
  // latest segmentation, so the old span remains valid as one indivisible unit.
  session_peer.live_conversion_key_() = "かれのいうこと";
  session_peer.live_conversion_preedit_() = "かれのいうこと";
  session_peer.live_conversion_value_() = "彼の言う事";
  live_preedit.Clear();
  segment = live_preedit.add_segment();
  segment->set_key("かれの");
  segment->set_value("彼の");
  segment->set_value_length(Util::CharsLen("彼の"));
  segment = live_preedit.add_segment();
  segment->set_key("いうこと");
  segment->set_value("言う事");
  segment->set_value_length(Util::CharsLen("言う事"));

  const auto merged = session_peer.MergeStablePresentationSpans(
      "彼の言うこと", previous_spans);
  ASSERT_EQ(merged.size(), 1);
  EXPECT_EQ(merged[0].key, "かれのいう");
  EXPECT_EQ(merged[0].value, "彼の言う");
}

TEST_F(SessionTest,
       ZenzStableSpansInvalidateWhenNewZenzChangesPrefix) {
  MockEngine engine;
  CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  session_peer.live_conversion_key_() = "かれのいう";
  session_peer.live_conversion_preedit_() = "かれのいう";
  session_peer.live_conversion_value_() = "彼の言う";

  commands::Preedit& live_preedit =
      session_peer.live_conversion_preedit_output_();
  live_preedit.Clear();
  commands::Preedit::Segment* segment = live_preedit.add_segment();
  segment->set_key("かれの");
  segment->set_value("彼の");
  segment->set_value_length(Util::CharsLen("彼の"));
  segment = live_preedit.add_segment();
  segment->set_key("いう");
  segment->set_value("言う");
  segment->set_value_length(Util::CharsLen("言う"));

  const auto previous_spans =
      session_peer.BuildStablePresentationSpans("彼の言う");
  ASSERT_EQ(previous_spans.size(), 2);

  // The next Zenz result changes the second visible value.  The old second span
  // must be invalidated.  Current Mozc may establish a replacement only if its
  // own boundary/value now proves the new visible text.
  session_peer.live_conversion_value_() = "彼の云う";
  live_preedit.mutable_segment(1)->set_value("云う");
  live_preedit.mutable_segment(1)->set_value_length(Util::CharsLen("云う"));

  const auto merged = session_peer.MergeStablePresentationSpans(
      "彼の云う", previous_spans);
  ASSERT_EQ(merged.size(), 2);
  EXPECT_EQ(merged[0].key, "かれの");
  EXPECT_EQ(merged[0].value, "彼の");
  EXPECT_EQ(merged[1].key, "いう");
  EXPECT_EQ(merged[1].value, "云う");
}

TEST_F(SessionTest, LiveConversionHonorsRaisedMinKeyLength) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(3);
  session.SetConfig(config);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("あいう");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->key = "あいう";
  candidate->content_key = "あいう";
  candidate->value = "愛雨";

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  commands::Command command;
  InsertCharacterString("あいう", "aaa", &session, &command);

  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_TRUE(command.output().live_conversion());
  EXPECT_TRUE(EnsurePreedit("愛雨", command));
}

TEST_F(SessionTest,
       LiveConversionMaterializationPreservesPendingRomanTail) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_preedit_method(config::Config::ROMAN);
  config.set_dim_pending_roman_input(true);
  config.set_use_live_conversion(false);
  session.SetConfig(config);

  auto table = std::make_shared<composer::Table>();
  ASSERT_TRUE(table->InitializeWithRequestAndConfig(
      commands::Request::default_instance(), config));
  session.SetTable(table);

  commands::Command command;
  InsertCharacterChars("kyouhat", &session, &command);

  ASSERT_EQ(session.context().state(), ImeContext::COMPOSITION);
  ASSERT_EQ(session.context().composer().GetQueryForConversion(), "きょうはt");
  ASSERT_EQ(session.context().composer().GetStringForPreedit(), "きょうはt");
  ASSERT_EQ(session.context().composer().GetPendingRomanDisplayLength(), 1);

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("きょうはt");
  AddCandidate("きょうはt", "今日はt", live_segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(live_segments), Return(true)));

  config.set_use_live_conversion(true);
  session.SetConfig(config);

  command.Clear();
  ASSERT_TRUE(session_peer.MaybeStartLiveConversion(&command));

  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  ASSERT_TRUE(command.output().live_conversion());
  ASSERT_TRUE(command.output().has_preedit());

  const commands::Preedit& preedit = command.output().preedit();
  ASSERT_GE(preedit.segment_size(), 2);

  std::string joined_key;
  std::string joined_value;
  for (const commands::Preedit::Segment& segment : preedit.segment()) {
    joined_key.append(segment.key());
    joined_value.append(segment.value());
  }

  EXPECT_EQ(joined_key, "きょうはt");
  EXPECT_EQ(joined_value, "今日はt");

  for (int i = 0; i + 1 < preedit.segment_size(); ++i) {
    EXPECT_FALSE(preedit.segment(i).is_pending_roman());
  }

  const commands::Preedit::Segment& pending =
      preedit.segment(preedit.segment_size() - 1);
  EXPECT_EQ(pending.key(), "t");
  EXPECT_EQ(pending.value(), "t");
  EXPECT_EQ(pending.value_length(), 1);
  EXPECT_TRUE(pending.is_pending_roman());
}
TEST_F(SessionTest, ReadingCorrectionDoesNotOwnTheUnresolvedRomanTail) {
  for (bool dim : {false, true}) {
    MockEngine engine;
    auto converter = CreateEngineConverterMock(&engine);
    Session session(engine);
    SessionTestPeer peer(session);
    InitSessionToPrecomposition(&session);
    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_preedit_method(config::Config::ROMAN);
    config.set_use_live_conversion(false);
    config.set_dim_pending_roman_input(dim);
    session.SetConfig(config);
    auto table = std::make_shared<composer::Table>();
    ASSERT_TRUE(table->InitializeWithRequestAndConfig(
        commands::Request::default_instance(), config));
    session.SetTable(table);

    commands::Command command;
    InsertCharacterChars("fuinkit", &session, &command);
    Segments segments;
    auto* segment = segments.add_segment();
    segment->set_key("ふいんきt");
    AddCandidate("ふいんきt", "雰囲気t", segment);
    auto* candidate = segment->mutable_candidate(0);
    candidate->attributes |= converter::Attribute::SPELLING_CORRECTION;
    candidate->reading_correction =
        converter::Candidate::ReadingCorrection::kSpelling;
    candidate->corrected_reading = "ふんいきt";
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

    config.set_use_live_conversion(true);
    session.SetConfig(config);
    command.Clear();
    ASSERT_TRUE(peer.MaybeStartLiveConversion(&command));
    const auto& preedit = command.output().preedit();
    if (!dim) {
      ASSERT_EQ(preedit.segment_size(), 1);
      EXPECT_EQ(preedit.segment(0).key(), "ふいんきt");
      EXPECT_EQ(preedit.segment(0).corrected_reading(), "ふんいきt");
      EXPECT_FALSE(preedit.segment(0).is_pending_roman());
      continue;
    }
    ASSERT_EQ(preedit.segment_size(), 2);
    EXPECT_EQ(preedit.segment(0).key(), "ふいんき");
    EXPECT_EQ(preedit.segment(0).corrected_reading(), "ふんいき");
    EXPECT_TRUE(preedit.segment(1).is_pending_roman());
    EXPECT_FALSE(preedit.segment(1).has_corrected_reading());
    EXPECT_FALSE(preedit.segment(1).has_reading_correction_type());
  }
}

TEST_F(SessionTest, LiveConversionMarksARomanSegmentWithoutDimming) {
  // Without the dimmed presentation, live conversion still marks a last
  // segment that is the unresolved roman alone, and splits nothing.
  struct Case {
    std::vector<std::pair<std::string, std::string>> segments;
    bool marked;
  };
  const Case cases[] = {
      // "b" of its own after "かい": marked.
      {{{"かい", "貝"}, {"b", "b"}}, true},
      // The roman inside the last word: left as it is, unsplit.
      {{{"かいb", "貝ｂ"}}, false},
  };
  for (const Case& c : cases) {
    MockEngine engine;
    auto converter = CreateEngineConverterMock(&engine);
    Session session(engine);
    SessionTestPeer peer(session);
    InitSessionToPrecomposition(&session);
    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_preedit_method(config::Config::ROMAN);
    config.set_use_live_conversion(false);
    ASSERT_FALSE(config.dim_pending_roman_input());
    session.SetConfig(config);
    auto table = std::make_shared<composer::Table>();
    ASSERT_TRUE(table->InitializeWithRequestAndConfig(
        commands::Request::default_instance(), config));
    session.SetTable(table);

    commands::Command command;
    InsertCharacterChars("kaib", &session, &command);
    Segments segments;
    for (const auto& [key, value] : c.segments) {
      auto* segment = segments.add_segment();
      segment->set_key(key);
      AddCandidate(key, value, segment);
    }
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

    config.set_use_live_conversion(true);
    session.SetConfig(config);
    command.Clear();
    ASSERT_TRUE(peer.MaybeStartLiveConversion(&command));
    const auto& preedit = command.output().preedit();
    ASSERT_EQ(preedit.segment_size(), c.segments.size());
    for (int i = 0; i < preedit.segment_size(); ++i) {
      EXPECT_EQ(preedit.segment(i).key(), c.segments[i].first);
      EXPECT_EQ(preedit.segment(i).value(), c.segments[i].second);
      EXPECT_EQ(preedit.segment(i).is_pending_roman(),
                c.marked && i + 1 == preedit.segment_size());
    }
  }
}

TEST_F(SessionTest,
       PendingLiveConversionDimmingPreservesSuffixKeyAndValue) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_preedit_method(config::Config::ROMAN);
  config.set_dim_pending_roman_input(true);
  config.set_use_live_conversion(false);
  session.SetConfig(config);

  auto table = std::make_shared<composer::Table>();
  ASSERT_TRUE(table->InitializeWithRequestAndConfig(
      commands::Request::default_instance(), config));
  session.SetTable(table);

  commands::Command command;
  InsertCharacterChars("kyouhat", &session, &command);

  ASSERT_EQ(session.context().state(), ImeContext::COMPOSITION);
  ASSERT_EQ(session.context().composer().GetQueryForConversion(), "きょうはt");
  ASSERT_EQ(session.context().composer().GetStringForPreedit(), "きょうはt");
  ASSERT_EQ(session.context().composer().GetPendingRomanDisplayLength(), 1);

  session_peer.live_conversion_key_() = "きょうは";
  session_peer.live_conversion_preedit_() = "きょうは";
  session_peer.live_conversion_value_() = "今日は";

  commands::Preedit& live_preedit =
      session_peer.live_conversion_preedit_output_();
  live_preedit.Clear();
  commands::Preedit::Segment* segment = live_preedit.add_segment();
  segment->set_key("きょうは");
  segment->set_value("今日は");
  segment->set_value_length(Util::CharsLen("今日は"));

  command.Clear();
  ASSERT_TRUE(session_peer.OutputPendingLiveConversion(&command));
  ASSERT_TRUE(command.output().has_preedit());

  const commands::Preedit& preedit = command.output().preedit();
  ASSERT_EQ(preedit.segment_size(), 2);
  EXPECT_EQ(preedit.segment(0).key(), "きょうは");
  EXPECT_EQ(preedit.segment(0).value(), "今日は");
  EXPECT_FALSE(preedit.segment(0).is_pending_roman());
  EXPECT_EQ(preedit.segment(1).key(), "t");
  EXPECT_EQ(preedit.segment(1).value(), "t");
  EXPECT_TRUE(preedit.segment(1).is_pending_roman());

  std::string joined_key;
  std::string joined_value;
  for (const commands::Preedit::Segment& current : preedit.segment()) {
    joined_key.append(current.key());
    joined_value.append(current.value());
  }
  EXPECT_EQ(joined_key, session.context().composer().GetQueryForConversion());
  EXPECT_EQ(joined_value, "今日はt");
}

TEST_F(SessionTest,
       LiveConversionRunsConverterForDictionaryBackedExpressiveKanaAtoms) {
  constexpr absl::string_view kExpressiveAtoms[] = {
      "うっそ",
      "うっそー",
      "うっそん",
      "うっっそ",
      "うっっっそーん",
      "くっそ",
      "くっそー",
      "くっっそ",
      "くっっっそー",
      "やっば",
      "やっっばい",
      "やっべぇ",
      "やっっべー",
      "すっご",
      "すっっごい",
      "すっげぇ",
      "すっっげー",
      "すっくな",
      "すっくねぇ",
      "すっぱ",
      "すっぺぇ",
      "こっわ",
      "こっっわい",
      "つっよ",
      "つっっよい",
      "つっら",
      "つっれぇ",
      "でっか",
      "でっっかい",
      "なっが",
      "なっっがい",
      "たっか",
      "たっけぇ",
      "ちっさ",
      "ちっちゃ",
      "ちっせぇ",
      "ひっく",
      "ひっろ",
      "さっむ",
      "さっみぃ",
      "さっみい",
      "あっつ",
      "あっちぃ",
      "あっちい",
      "あっっか",
      "うっま",
      "うっめぇ",
      "うっざ",
      "うっぜぇ",
      "うっす",
      "かっる",
      "きっつ",
      "きっちぃ",
      "きっも",
      "きっれい",
      "だっる",
      "だっりぃ",
      "だっさ",
      "だっせぇ",
      "えっぐ",
      "えっっぐ",
      "えっぐい",
      "えっっぐい",
      "くっさ",
      "くっせ",
      "くっっせ",
      "くっせぇ",
      "くっろ",
      "おっも",
      "おっそ",
      "はっや",
      "めっちゃ",
      "めっっちゃ",
      "もっっと",
      "もっっっと",
      "ねっむ",
      "ほっそ",
      "せっま",
      "みっじか",
      "しっろ",
      "ちっす",
      "ちっっす",
      "ちーっす",
      "ちぃーっす",
      "ちょっす",
      "ちょーっす",
      "ちょりっす",
      "ちょりーっす",
      "うひょ",
      "うひょー",
      "うひょーん",
      "うっひょ",
      "うっひょー",
      "うっひょーん",
      "うひゃ",
      "うひゃー",
      "うひゃ～",
      "うひゃーん",
      "うっひゃ",
      "うっひゃー",
      "ほほう",
      "ほっほーん",
      "くちゃ",
      "くちょ",
      "ぐちょ",
      "ぐちょっ",
      "ぐちょぐちょ",
      "ぐちょぐちょっ",
      "ぐちょっと",
      "どろっ",
      "どろどろ",
      "とろっ",
      "さわっ",
      "つるっ",
      "つるつる",
      "ほえー",
      "ほえ～",
      "ほぇ",
      "ほぇー",
      "ほぇ～",
      "ほえぇ",
      "ほえぇー",
      "ほえぇ～",
      "ほぇぇ",
      "ほぇぇー",
      "ほぇぇ～",
  };

  for (absl::string_view expressive_atom : kExpressiveAtoms) {
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);

    Session session(engine);
    InitSessionToPrecomposition(&session);

    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(true);
    session.SetConfig(config);

    std::vector<absl::string_view> chars;
    for (absl::string_view c : Utf8AsChars(expressive_atom)) {
      chars.push_back(c);
    }
    ASSERT_FALSE(chars.empty());

    std::string prefix;
    std::string prefix_key_codes;
    for (size_t i = 0; i + 1 < chars.size(); ++i) {
      absl::StrAppend(&prefix, chars[i]);
      prefix_key_codes.push_back('a');
    }

    // Prefixes may be held as composition or may attempt live conversion.
    // The assertion below is only about the completed dictionary-backed
    // expressive word.
    EXPECT_CALL(*converter, StartConversion(_, _))
        .Times(::testing::AnyNumber())
        .WillRepeatedly(Return(false));

    commands::Command command;
    InsertCharacterString(prefix, prefix_key_codes, &session, &command);

    Mock::VerifyAndClearExpectations(converter.get());

    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key(std::string(expressive_atom));
    converter::Candidate* candidate = segment->add_candidate();
    candidate->key = std::string(expressive_atom);
    candidate->content_key = std::string(expressive_atom);
    candidate->value = std::string(expressive_atom);

    EXPECT_CALL(*converter, StartConversion(_, _))
        .Times(AtLeast(1))
        .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));

    command.Clear();
    InsertCharacterString(chars.back(), "a", &session, &command);

    EXPECT_EQ(session.context().composer().GetQueryForConversion(),
              expressive_atom);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
    EXPECT_TRUE(command.output().live_conversion());

    Mock::VerifyAndClearExpectations(converter.get());
  }
}

TEST_F(SessionTest, LiveConversionRunsConverterForFormerSokuonExpressivePrefixes) {
  constexpr absl::string_view kExpressivePrefixes[] = {
      "うっひ",
      "うっっひ",

      "うっ",
      "うっっ",
      "くっ",
      "くっっ",

      "やっ",
      "やっっ",
      "すっ",
      "すっっ",
      "こっ",
      "こっっ",
      "つっ",
      "つっっ",
      "でっ",
      "でっっ",
      "なっ",
      "なっっ",
      "たっ",
      "たっっ",
      "ちっ",
      "ちっっ",
      "ひっ",
      "ひっっ",
      "さっ",
      "さっっ",
      "あっ",
      "あっっ",
      "かっ",
      "かっっ",
      "きっ",
      "きっっ",
      "だっ",
      "だっっ",
      "えっ",
      "えっっ",
      "まっ",
      "まっっ",
      "おっ",
      "おっっ",
      "はっ",
      "はっっ",
      "めっ",
      "めっっ",
      "もっ",
      "もっっ",
      "ねっ",
      "ねっっ",
      "ほっ",
      "ほっっ",
      "せっ",
      "せっっ",
      "みっ",
      "みっっ",
      "しっ",
      "しっっ",

      "ちーっ",
      "ちぃーっ",
      "ちょーっ",
      "ちょりーっ",
  };

  for (absl::string_view expressive_prefix : kExpressivePrefixes) {
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);

    Session session(engine);
    InitSessionToPrecomposition(&session);

    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(true);
    session.SetConfig(config);

    std::vector<absl::string_view> chars;
    for (absl::string_view c : Utf8AsChars(expressive_prefix)) {
      chars.push_back(c);
    }
    ASSERT_FALSE(chars.empty());

    std::string preceding_prefix;
    std::string preceding_key_codes;
    for (size_t i = 0; i + 1 < chars.size(); ++i) {
      absl::StrAppend(&preceding_prefix, chars[i]);
      preceding_key_codes.push_back('a');
    }

    EXPECT_CALL(*converter, StartConversion(_, _))
        .Times(::testing::AnyNumber())
        .WillRepeatedly(Return(false));

    commands::Command command;
    InsertCharacterString(preceding_prefix, preceding_key_codes,
                          &session, &command);

    Mock::VerifyAndClearExpectations(converter.get());

    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key(std::string(expressive_prefix));
    converter::Candidate* candidate = segment->add_candidate();
    candidate->key = std::string(expressive_prefix);
    candidate->content_key = std::string(expressive_prefix);
    candidate->value = std::string(expressive_prefix);

    EXPECT_CALL(*converter, StartConversion(_, _))
        .Times(AtLeast(1))
        .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));

    command.Clear();
    InsertCharacterString(chars.back(), "a", &session, &command);

    EXPECT_EQ(session.context().composer().GetQueryForConversion(),
              expressive_prefix);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
    EXPECT_TRUE(command.output().live_conversion());

    Mock::VerifyAndClearExpectations(converter.get());
  }
}
TEST_F(SessionTest,
       LiveConversionDoesNotSpecialCaseCasualSsuGreetingRomanPendingPrefixes) {
  struct TestCase {
    absl::string_view kana_prefix;
    absl::string_view roman_suffix;
    absl::string_view expected_query;
  };

  constexpr TestCase kTestCases[] = {
      // Completed forms such as 「ちっす」 are now routed to the converter.
      // Do not special-case an unresolved ASCII suffix here either.
      {"ちょ", "r", "ちょr"},
  };

  for (const TestCase& test_case : kTestCases) {
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);

    Session session(engine);
    InitSessionToPrecomposition(&session);

    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(true);
    session.SetConfig(config);

    EXPECT_CALL(*converter, StartConversion(_, _))
        .Times(::testing::AnyNumber())
        .WillRepeatedly(Return(false));

    commands::Command command;
    const std::string dummy_key_codes(
        Util::CharsLen(test_case.kana_prefix), 'a');
    InsertCharacterString(test_case.kana_prefix, dummy_key_codes,
                          &session, &command);

    Mock::VerifyAndClearExpectations(converter.get());

    // Depending on the active composer table, this unresolved ASCII suffix may
    // remain pending inside the composer and may not reach live conversion yet.
    // The important property is that session no longer has a bespoke
    // expressive-kana suppression path for this case.
    EXPECT_CALL(*converter, StartConversion(_, _))
        .Times(::testing::AnyNumber())
        .WillRepeatedly(Return(false));

    command.Clear();
    InsertCharacterChars(test_case.roman_suffix, &session, &command);

    EXPECT_EQ(session.context().composer().GetQueryForConversion(),
              test_case.expected_query);
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);

    Mock::VerifyAndClearExpectations(converter.get());
  }
}

TEST_F(SessionTest, LiveConversionDoesNotHoldHohoAsExpressiveAtom) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter =
      CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  session.SetConfig(config);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("ほほ");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->key = "ほほ";
  candidate->content_key = "ほほ";
  candidate->value = "頬";

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(AtLeast(1))
      .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));

  commands::Command command;
  InsertCharacterString("ほほ", "ab", &session, &command);

  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_TRUE(command.output().live_conversion());
  EXPECT_PREEDIT("頬", command);
}

TEST_F(SessionTest, LiveConversionDoesNotHoldHouhouAsExpressiveAtom) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter =
      CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  session.SetConfig(config);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("ほうほう");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->key = "ほうほう";
  candidate->content_key = "ほうほう";
  candidate->value = "方法";

  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(AtLeast(1))
      .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));

  commands::Command command;
  InsertCharacterString("ほうほう", "abcd", &session, &command);

  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_TRUE(command.output().live_conversion());
  EXPECT_PREEDIT("方法", command);
}

TEST_F(SessionTest, LiveConversionDoesNotHoldNonExpressiveSokuonWords) {
  constexpr absl::string_view kKeys[] = {
      "うそ",
      "うっそう",
      "くそう",
      "まっって",
      "いっった",
      "きっかけ",
      "やっと",
      "ふんっか",
      "かって",
      "まって",

      "きれい",
      "つらい",
      "うざい",
      "すくない",
      "すっぱい",
      "すっっぱい",
      "おそい",
      "おもい",
      "はやい",
      "きもい",
      "ださい",
      "ねむい",
      "ほそい",
      "ひろい",
      "せまい",
      "みじかい",
      "しろい",
      "くろい",
      "うすい",

      "あっち",
      "きっちり",
      "めちゃくちゃ",
      "ちょっと",
      "ちょうど",
      "もっとく",
      "もっとも",

      "へいわ",
      "しゃっくり",
      "くちゃくちゃ",
      "くちょう",
      "とろとろ",
      "さわった",
  };

  for (absl::string_view key : kKeys) {
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);

    Session session(engine);
    InitSessionToPrecomposition(&session);

    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(true);
    session.SetConfig(config);

    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key(key);
    converter::Candidate* candidate = segment->add_candidate();
    candidate->key = std::string(key);
    candidate->content_key = std::string(key);
    candidate->value = std::string(key);

    EXPECT_CALL(*converter, StartConversion(_, _))
        .Times(AtLeast(1))
        .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));

    commands::Command command;
    const std::string dummy_key_codes(Util::CharsLen(key), 'a');
    InsertCharacterString(key, dummy_key_codes, &session, &command);

    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
    EXPECT_TRUE(command.output().live_conversion());

    Mock::VerifyAndClearExpectations(converter.get());
  }
}

TEST_F(SessionTest,
       LiveConversionDoesNotSpecialCaseExpressiveKanaWithPendingRomanSuffix) {
  struct TestCase {
    absl::string_view kana_prefix;
    absl::string_view roman_suffix;
    absl::string_view expected_query;
    absl::string_view expected_preedit;
  };

  constexpr TestCase kTestCases[] = {
      {"ふん", "l", "ふんl", "ふんl"},
      {"ふん", "lt", "ふんlt", "ふんlt"},
      {"ふんっ", "l", "ふんっl", "ふんっl"},
      {"ふんっ", "lt", "ふんっlt", "ふんっlt"},
      {"ふんっっ", "l", "ふんっっl", "ふんっっl"},
      {"ふんっっ", "lt", "ふんっっlt", "ふんっっlt"},
      {"ふむ", "l", "ふむl", "ふむl"},
      {"ふむっ", "lt", "ふむっlt", "ふむっlt"},
      {"ほう", "lt", "ほうlt", "ほうlt"},
      {"ほうっ", "lt", "ほうっlt", "ほうっlt"},
      {"はっ", "p", "はっp", "はっp"},
      {"ほっ", "t", "ほっt", "ほっt"},
      {"ちっ", "p", "ちっp", "ちっp"},
      {"あっ", "p", "あっp", "あっp"},
  };

  for (const TestCase& test_case : kTestCases) {
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);

    Session session(engine);
    InitSessionToPrecomposition(&session);

    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(true);
    session.SetConfig(config);

    // Setting up the kana prefix may run live conversion for an earlier stable
    // prefix.  This test only verifies the behavior after the unresolved ASCII
    // suffix is appended.
    EXPECT_CALL(*converter, StartConversion(_, _))
        .Times(::testing::AnyNumber())
        .WillRepeatedly(Return(false));

    commands::Command command;
    const std::string prefix_key_codes(
        Util::CharsLen(test_case.kana_prefix), 'a');
    InsertCharacterString(test_case.kana_prefix, prefix_key_codes,
                          &session, &command);

    Mock::VerifyAndClearExpectations(converter.get());

    // An unresolved ASCII suffix must not be held by expressive-kana guards.
    // The active romaji table is user-configurable, so this path must go
    // through ordinary live conversion instead of being suppressed in session.
    EXPECT_CALL(*converter, StartConversion(_, _))
        .Times(AtLeast(1))
        .WillRepeatedly(Return(false));

    command.Clear();
    InsertCharacterChars(test_case.roman_suffix, &session, &command);

    EXPECT_EQ(session.context().composer().GetQueryForConversion(),
              test_case.expected_query);
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
    EXPECT_FALSE(command.output().live_conversion());
    EXPECT_FALSE(command.output().live_conversion_pending());
    EXPECT_TRUE(EnsurePreedit(test_case.expected_preedit, command));

    Mock::VerifyAndClearExpectations(converter.get());
  }
}

TEST_F(SessionTest,
       LiveConversionRunsConverterForSokuonWithPendingRomanSuffix) {
  struct TestCase {
    absl::string_view kana_prefix;
    absl::string_view roman_suffix;
    absl::string_view expected_query;
  };

  constexpr TestCase kTestCases[] = {
      {"ごしっ", "k", "ごしっk"},
      {"しっ", "p", "しっp"},
      {"はっ", "p", "はっp"},
      {"ほっ", "t", "ほっt"},
      {"ちっ", "p", "ちっp"},
      {"あっ", "p", "あっp"},
  };

  for (const TestCase& test_case : kTestCases) {
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);

    Session session(engine);
    InitSessionToPrecomposition(&session);

    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(true);
    session.SetConfig(config);

    // Setting up the kana prefix may run live conversion for an earlier stable
    // prefix such as 「ごし」.  This test only verifies the behavior after the
    // pending roman suffix is appended.
    EXPECT_CALL(*converter, StartConversion(_, _))
        .Times(::testing::AnyNumber())
        .WillRepeatedly(Return(false));

    commands::Command command;
    const std::string prefix_key_codes(
        Util::CharsLen(test_case.kana_prefix), 'a');
    InsertCharacterString(test_case.kana_prefix, prefix_key_codes,
                          &session, &command);

    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
    Mock::VerifyAndClearExpectations(converter.get());

    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key(std::string(test_case.expected_query));
    converter::Candidate* candidate = segment->add_candidate();
    candidate->key = std::string(test_case.expected_query);
    candidate->content_key = std::string(test_case.expected_query);
    candidate->value = std::string(test_case.expected_query);

    EXPECT_CALL(*converter, StartConversion(_, _))
        .Times(AtLeast(1))
        .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));

    command.Clear();
    InsertCharacterChars(test_case.roman_suffix, &session, &command);

    EXPECT_EQ(session.context().composer().GetQueryForConversion(),
              test_case.expected_query);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
    EXPECT_TRUE(command.output().live_conversion());

    Mock::VerifyAndClearExpectations(converter.get());
  }
}

TEST_F(SessionTest,
       LiveConversionDoesNotSpecialCaseEvaluativeSlangWithPendingRomanSuffix) {
  struct TestCase {
    absl::string_view kana_prefix;
    absl::string_view roman_suffix;
    absl::string_view expected_query;
    absl::string_view expected_preedit;
  };

  constexpr TestCase kTestCases[] = {
      {"これやっ", "b", "これやっb", "これやっb"},
      {"まじでなっ", "g", "まじでなっg", "まじでなっg"},
      {"しっ", "r", "しっr", "しっr"},
  };

  for (const TestCase& test_case : kTestCases) {
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);

    Session session(engine);
    InitSessionToPrecomposition(&session);

    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(true);
    session.SetConfig(config);

    EXPECT_CALL(*converter, StartConversion(_, _))
        .Times(::testing::AnyNumber())
        .WillRepeatedly(Return(false));

    commands::Command command;
    const std::string prefix_key_codes(
        Util::CharsLen(test_case.kana_prefix), 'a');
    InsertCharacterString(test_case.kana_prefix, prefix_key_codes,
                          &session, &command);

    Mock::VerifyAndClearExpectations(converter.get());

    // Do not infer the next kana from the pending ASCII suffix here.  The
    // active romaji table is user-configurable, so evaluative slang prefixes
    // with unresolved ASCII should go through the ordinary live-conversion
    // path instead of being suppressed by a hard-coded romanization table.
    EXPECT_CALL(*converter, StartConversion(_, _))
        .Times(AtLeast(1))
        .WillRepeatedly(Return(false));

    command.Clear();
    InsertCharacterChars(test_case.roman_suffix, &session, &command);

    EXPECT_EQ(session.context().composer().GetQueryForConversion(),
              test_case.expected_query);
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
    EXPECT_FALSE(command.output().live_conversion());
    EXPECT_TRUE(EnsurePreedit(test_case.expected_preedit, command));

    Mock::VerifyAndClearExpectations(converter.get());
  }
}

TEST_F(SessionTest, LiveConversionPreservesPendingRomanBeforeCustomSymbol) {
  struct TestCase {
    absl::string_view input;
    absl::string_view query;
    absl::string_view value;
  };
  constexpr TestCase kCases[] = {
      {"an)", "あん)", "あん）"},
      {"ain)", "あいん)", "あいん）"},
      {"ann)", "あん)", "あん）"},
      {"ana", "あな", "あな"},
  };

  {
    for (const TestCase& test_case : kCases) {
      SCOPED_TRACE(test_case.input);
      MockEngine engine;
      std::shared_ptr<MockConverter> converter =
          CreateEngineConverterMock(&engine);
      Session session(engine);
      InitSessionToPrecomposition(&session);

      config::Config config;
      config::ConfigHandler::GetDefaultConfig(&config);
      config.set_use_live_conversion(true);
      config.set_live_conversion_min_key_length(2);
      config.set_use_direct_commit(false);
      config.set_use_zenz_live_correction(false);
      // Deliberately omit a standalone ')' rule. The combined n) rule must
      // still receive the pending n across an intervening live conversion.
      config.set_custom_roman_table(
          "a\tあ\n"
          "i\tい\n"
          "n\tん\n"
          "nn\tん\n"
          "na\tな\n"
          "n)\tん）\n");
      session.SetConfig(config);
      auto table = std::make_shared<composer::Table>();
      ASSERT_TRUE(table->InitializeWithRequestAndConfig(
          commands::Request::default_instance(), config));
      session.SetTable(table);

      EXPECT_CALL(*converter, StartConversion(_, _))
          .Times(AtLeast(1))
          .WillRepeatedly(
              [](const ConversionRequest& request, Segments* segments) {
                segments->Clear();
                Segment* segment = segments->add_segment();
                segment->set_key(request.key());
                std::string value(request.key());
                if (value.ends_with(')')) {
                  value.replace(value.size() - 1, 1, "）");
                }
                AddCandidate(request.key(), value, segment);
                return true;
              });

      commands::Command command;
      for (const char key : test_case.input) {
        ASSERT_TRUE(SendKey(std::string(1, key), &session, &command));
        if (command.output().live_conversion() &&
            !command.output().live_conversion_pending()) {
          EXPECT_FALSE(session.context().composer().is_new_input());
        }
      }
      EXPECT_EQ(session.context().composer().GetQueryForConversion(),
                test_case.query);
      EXPECT_TRUE(EnsurePreedit(test_case.value, command));
      EXPECT_FALSE(command.output().has_result());
      ASSERT_TRUE(
          SendSpecialKey(commands::KeyEvent::ENTER, &session, &command));
      EXPECT_RESULT(test_case.value, command);
      EXPECT_EQ(command.output().result().key(), test_case.query);
    }
  }
}

TEST_F(SessionTest, ExplicitConversionStillStartsNewComposerInput) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  session.SetConfig(config);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("あん");
  AddCandidate("あん", "あん", segment);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  commands::Command command;
  InsertCharacterChars("an", &session, &command);
  ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::SPACE, &session, &command));
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_TRUE(session.context().composer().is_new_input());
}

// Shift+letter commits the live conversion shown, as Enter does (and is
// learned as Enter's is), then types the letter in ASCII.
TEST_F(SessionTest,
       LiveConversionShiftAsciiCommitsVisibleResultBeforeAsciiInput) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_use_zenz_live_correction(false);
  config.set_shift_key_mode_switch(config::Config::ASCII_INPUT_MODE);
  session.SetConfig(config);

  Segments live_segments;
  Segment* live_segment = live_segments.add_segment();
  live_segment->set_key("きょう");
  AddCandidate("きょう", "今日", live_segment);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(live_segments), Return(true)));

  commands::Command command;
  InsertCharacterString("きょう", "kyou", &session, &command);
  ASSERT_EQ(session.context().composer().GetQueryForConversion(), "きょう");
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  ASSERT_TRUE(EnsurePreedit("今日", command));
  Mock::VerifyAndClearExpectations(converter.get());

  EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _))
      .WillOnce(Return(true));
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(SetArgPointee<1>(Segments()));
  command.Clear();
  ASSERT_TRUE(SendKey("A", &session, &command));

  EXPECT_RESULT("今日", command);
  EXPECT_PREEDIT("A", command);
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
}

TEST_F(SessionTest, PendingDirectCommitLearningIsNotCreatedForPrivateInput) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  session_peer.context_()
      ->mutable_client_context()
      ->set_is_private_input(true);

  commands::Command committed_command;
  committed_command.mutable_output()->mutable_result()->set_key("あめ");
  committed_command.mutable_output()->mutable_result()->set_value("雨");

  EXPECT_FALSE(session_peer.SetPendingDirectCommitLearningFromCommittedResult(
      committed_command, "private_input"));
  EXPECT_FALSE(session_peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest, CustomBackspaceCommandDoesNotUndoDirectCommit) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Precomposition\tBackspace\tIMEOff\n");
  session.SetConfig(config);
  session.SetKeyMapManager(
      std::make_shared<keymap::KeyMapManager>(config));

  commands::Command committed;
  committed.mutable_output()->mutable_result()->set_key("あめ");
  committed.mutable_output()->mutable_result()->set_value("雨");
  ASSERT_TRUE(peer.SetPendingDirectCommitLearningFromCommittedResult(
      committed, "test_custom_backspace"));
  ASSERT_TRUE(peer.pending_direct_commit_learning_().pending);

  EXPECT_CALL(*converter, RevertConversion(_)).Times(0);
  commands::Command command;
  ASSERT_TRUE(SendKey("Backspace", &session, &command));
  EXPECT_FALSE(peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest, PendingDirectCommitLearningIsConfirmedByNextTextInput) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  commands::Command committed_command;
  committed_command.mutable_output()->mutable_result()->set_key("あめ");
  committed_command.mutable_output()->mutable_result()->set_value("雨");

  EXPECT_TRUE(session_peer.SetPendingDirectCommitLearningFromCommittedResult(
      committed_command, "test_direct_commit"));

  ASSERT_TRUE(session_peer.pending_direct_commit_learning_().pending);
  EXPECT_EQ(session_peer.pending_direct_commit_learning_().key, "あめ");
  EXPECT_EQ(session_peer.pending_direct_commit_learning_().value, "雨");
  EXPECT_EQ(session_peer.pending_direct_commit_learning_().reason,
            "test_direct_commit");
  EXPECT_NE(session_peer.pending_direct_commit_learning_().revert_context,
            nullptr);

  commands::KeyEvent key;
  key.set_key_code('a');

  session_peer.HandlePendingDirectCommitLearningForKeyEvent(key);

  EXPECT_FALSE(session_peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest, StandardBackspaceRevertsPendingDirectCommitWhenOff) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_session_keymap(config::Config::MSIME);
  config.set_preserve_learning_on_commit_undo(false);
  session.SetConfig(config);
  session.SetKeyMapManager(
      std::make_shared<keymap::KeyMapManager>(config));

  commands::Command committed;
  committed.mutable_output()->mutable_result()->set_key("あめ");
  committed.mutable_output()->mutable_result()->set_value("雨");
  ASSERT_TRUE(peer.SetPendingDirectCommitLearningFromCommittedResult(
      committed, "test_standard_backspace_off"));
  ASSERT_TRUE(peer.pending_direct_commit_learning_().pending);

  EXPECT_CALL(*converter, RevertConversion(_)).Times(AtLeast(1));
  commands::Command command;
  ASSERT_TRUE(SendKey("Backspace", &session, &command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_FALSE(peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest, StandardBackspacePreservesPendingDirectCommitWhenOn) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_session_keymap(config::Config::MSIME);
  config.set_preserve_learning_on_commit_undo(true);
  session.SetConfig(config);
  session.SetKeyMapManager(
      std::make_shared<keymap::KeyMapManager>(config));

  commands::Command committed;
  committed.mutable_output()->mutable_result()->set_key("あめ");
  committed.mutable_output()->mutable_result()->set_value("雨");
  ASSERT_TRUE(peer.SetPendingDirectCommitLearningFromCommittedResult(
      committed, "test_standard_backspace_on"));
  ASSERT_TRUE(peer.pending_direct_commit_learning_().pending);

  EXPECT_CALL(*converter, RevertConversion(_)).Times(0);
  commands::Command command;
  ASSERT_TRUE(SendKey("Backspace", &session, &command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_FALSE(peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest, ExplicitLearningCancelRollsBackPendingDirectCommit) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Precomposition\tCtrl Shift Backspace\tCancelLastLearning\n");
  config.set_preserve_learning_on_commit_undo(true);
  session.SetConfig(config);
  session.SetKeyMapManager(
      std::make_shared<keymap::KeyMapManager>(config));

  commands::Command committed;
  committed.mutable_output()->mutable_result()->set_key("あめ");
  committed.mutable_output()->mutable_result()->set_value("雨");
  ASSERT_TRUE(peer.SetPendingDirectCommitLearningFromCommittedResult(
      committed, "test_explicit_learning_cancel"));
  ASSERT_TRUE(peer.pending_direct_commit_learning_().pending);

  EXPECT_CALL(*converter, RevertConversion(_)).Times(1);
  commands::Command command;
  ASSERT_TRUE(SendKey("Ctrl Shift Backspace", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_deletion_range());
  EXPECT_FALSE(peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest, PendingDirectCommitLearningKeyEventBackspaceConfirmsInsertion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  commands::Command committed_command;
  committed_command.mutable_output()->mutable_result()->set_key("あめ");
  committed_command.mutable_output()->mutable_result()->set_value("雨");

  EXPECT_TRUE(session_peer.SetPendingDirectCommitLearningFromCommittedResult(
      committed_command, "test_direct_commit"));

  ASSERT_TRUE(session_peer.pending_direct_commit_learning_().pending);

  commands::KeyEvent key;
  key.set_special_key(commands::KeyEvent::BACKSPACE);

  // The raw event is no longer a rollback request after it was dispatched
  // as an insertion action.  Only the keymap-selected Revert cancels it.
  EXPECT_CALL(*converter, RevertConversion(_)).Times(0);
  session_peer.HandlePendingDirectCommitLearningForKeyEvent(key);
  EXPECT_FALSE(session_peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest, PendingDirectCommitLearningKeyEventEscapeConfirmsInsertion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  commands::Command committed_command;
  committed_command.mutable_output()->mutable_result()->set_key("あめ");
  committed_command.mutable_output()->mutable_result()->set_value("雨");

  EXPECT_TRUE(session_peer.SetPendingDirectCommitLearningFromCommittedResult(
      committed_command, "test_direct_commit"));

  ASSERT_TRUE(session_peer.pending_direct_commit_learning_().pending);

  commands::KeyEvent key;
  key.set_special_key(commands::KeyEvent::ESCAPE);

  EXPECT_CALL(*converter, RevertConversion(_)).Times(0);
  session_peer.HandlePendingDirectCommitLearningForKeyEvent(key);

  EXPECT_FALSE(session_peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest, PendingDirectCommitLearningIsDiscardedBySessionCommand) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  commands::Command committed_command;
  committed_command.mutable_output()->mutable_result()->set_key("あめ");
  committed_command.mutable_output()->mutable_result()->set_value("雨");

  EXPECT_TRUE(session_peer.SetPendingDirectCommitLearningFromCommittedResult(
      committed_command, "test_direct_commit"));

  ASSERT_TRUE(session_peer.pending_direct_commit_learning_().pending);

  session_peer.HandlePendingDirectCommitLearningForSessionCommand(
      commands::SessionCommand::REVERT);

  EXPECT_FALSE(session_peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest,
       PendingDirectCommitLearningResetContextClosesRollbackWindow) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  commands::Command committed_command;
  committed_command.mutable_output()->mutable_result()->set_key("あめ");
  committed_command.mutable_output()->mutable_result()->set_value("雨");

  EXPECT_TRUE(session_peer.SetPendingDirectCommitLearningFromCommittedResult(
      committed_command, "test_direct_commit"));
  ASSERT_TRUE(session_peer.pending_direct_commit_learning_().pending);

  EXPECT_CALL(*converter, RevertConversion(_)).Times(0);
  session_peer.HandlePendingDirectCommitLearningForSessionCommand(
      commands::SessionCommand::RESET_CONTEXT);

  EXPECT_FALSE(session_peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest,
       PendingDirectCommitLearningSurvivesTurnOffImeSessionCommandHandler) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  commands::Command committed_command;
  committed_command.mutable_output()->mutable_result()->set_key("あめ");
  committed_command.mutable_output()->mutable_result()->set_value("雨");

  EXPECT_TRUE(session_peer.SetPendingDirectCommitLearningFromCommittedResult(
      committed_command, "test_direct_commit"));

  ASSERT_TRUE(session_peer.pending_direct_commit_learning_().pending);

  EXPECT_CALL(*converter, RevertConversion(_)).Times(0);
  session_peer.HandlePendingDirectCommitLearningForSessionCommand(
      commands::SessionCommand::TURN_OFF_IME);

  EXPECT_TRUE(session_peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest, PendingDirectCommitLearningIsConfirmedByIMEOff) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  commands::Command committed_command;
  committed_command.mutable_output()->mutable_result()->set_key("あめ");
  committed_command.mutable_output()->mutable_result()->set_value("雨");

  EXPECT_TRUE(session_peer.SetPendingDirectCommitLearningFromCommittedResult(
      committed_command, "test_direct_commit"));

  ASSERT_TRUE(session_peer.pending_direct_commit_learning_().pending);

  commands::Command command;
  EXPECT_CALL(*converter, RevertConversion(_)).Times(0);
  EXPECT_TRUE(session.IMEOff(&command));

  EXPECT_FALSE(session_peer.pending_direct_commit_learning_().pending);
  EXPECT_EQ(session.context().state(), ImeContext::DIRECT);
}

TEST_F(SessionTest, PendingDirectCommitLearningIsConfirmedByMakeSureIMEOff) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  commands::Command committed_command;
  committed_command.mutable_output()->mutable_result()->set_key("あめ");
  committed_command.mutable_output()->mutable_result()->set_value("雨");

  EXPECT_TRUE(session_peer.SetPendingDirectCommitLearningFromCommittedResult(
      committed_command, "test_direct_commit"));

  ASSERT_TRUE(session_peer.pending_direct_commit_learning_().pending);

  commands::Command command;
  EXPECT_CALL(*converter, RevertConversion(_)).Times(0);
  EXPECT_TRUE(session.MakeSureIMEOff(&command));

  EXPECT_FALSE(session_peer.pending_direct_commit_learning_().pending);
  EXPECT_EQ(session.context().state(), ImeContext::DIRECT);
}

TEST_F(SessionTest, PendingDirectCommitLearningIgnoresEmptyResult) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  commands::Command committed_command;

  EXPECT_FALSE(session_peer.SetPendingDirectCommitLearningFromCommittedResult(
      committed_command, "test_direct_commit"));

  EXPECT_FALSE(session_peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest, TestSendKey) {
  MockEngine engine;
  auto converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;

  // Precomposition status
  TestSendKey("Up", &session, &command);
  EXPECT_FALSE(command.output().consumed());

  SendKey("Up", &session, &command);
  EXPECT_FALSE(command.output().consumed());

  // InsertSpace on Precomposition status
  // TODO(komatsu): Test both cases of config.ascii_character_form() is
  // FULL_WIDTH and HALF_WIDTH.
  TestSendKey("Space", &session, &command);
  const bool consumed_on_testsendkey = command.output().consumed();
  SendKey("Space", &session, &command);
  const bool consumed_on_sendkey = command.output().consumed();
  EXPECT_EQ(consumed_on_sendkey, consumed_on_testsendkey);

  // Precomposition status
  TestSendKey("G", &session, &command);
  EXPECT_TRUE(command.output().consumed());
  SendKey("G", &session, &command);
  EXPECT_TRUE(command.output().consumed());

  // Composition status
  TestSendKey("Up", &session, &command);
  EXPECT_TRUE(command.output().consumed());
  SendKey("Up", &session, &command);
  EXPECT_TRUE(command.output().consumed());
}

TEST_F(SessionTest, UpdateComposition) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  commands::Input* input = command.mutable_input();
  input->set_type(commands::Input::SEND_COMMAND);
  input->mutable_command()->set_type(
      commands::SessionCommand::UPDATE_COMPOSITION);
  commands::SessionCommand::CompositionEvent* composition_event =
      input->mutable_command()->add_composition_events();
  composition_event->set_composition_string("かん字");
  composition_event->set_probability(1.0);

  EXPECT_TRUE(session.UpdateComposition(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().preedit().segment(0).value(), "かん字");
}

TEST_F(SessionTest, SendCommand) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
  InsertCharacterChars("kanji", &session, &command);

  // REVERT
  SendCommand(commands::SessionCommand::REVERT, &session, &command);
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_candidate_window());

  // SUBMIT
  InsertCharacterChars("k", &session, &command);
  SendCommand(commands::SessionCommand::SUBMIT, &session, &command);
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT("k", command);
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_candidate_window());

  // SWITCH_COMPOSITION_MODE
  SendKey("a", &session, &command);
  EXPECT_SINGLE_SEGMENT("あ", command);

  SwitchCompositionMode(commands::FULL_ASCII, &session);

  SendKey("a", &session, &command);
  EXPECT_SINGLE_SEGMENT("あａ", command);

  // GET_STATUS
  SendCommand(commands::SessionCommand::GET_STATUS, &session, &command);
  // FULL_ASCII was set at the SWITCH_COMPOSITION_MODE testcase.
  SwitchCompositionMode(commands::FULL_ASCII, &session);

  // RESET_CONTEXT
  // test of reverting composition
  InsertCharacterChars("kanji", &session, &command);
  SendCommand(commands::SessionCommand::RESET_CONTEXT, &session, &command);
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_candidate_window());
  // test of resetting the history segements
  {
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);
    // ResetConversion is called twice, first in IMEOff through
    // InitSessionToPrecomposition() and then EchoBack() through
    // SendCommand().
    EXPECT_CALL(*converter, ResetConversion(_)).Times(2);
    Session session(engine);
    InitSessionToPrecomposition(&session);
    SendCommand(commands::SessionCommand::RESET_CONTEXT, &session, &command);
    EXPECT_FALSE(command.output().consumed());
  }
}

TEST_F(SessionTest, SwitchCompositionMode) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  {
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;

    // SWITCH_COMPOSITION_MODE
    SendKey("a", &session, &command);
    EXPECT_SINGLE_SEGMENT("あ", command);

    SwitchCompositionMode(commands::FULL_ASCII, &session);

    SendKey("a", &session, &command);
    EXPECT_SINGLE_SEGMENT("あａ", command);

    // GET_STATUS
    SendCommand(commands::SessionCommand::GET_STATUS, &session, &command);
    // FULL_ASCII was set at the SWITCH_COMPOSITION_MODE testcase.
    EXPECT_EQ(command.output().mode(), commands::FULL_ASCII);
  }

  {
    // Confirm that we can change the mode from DIRECT
    // to other modes directly (without IMEOn command).
    Session session(engine);
    InitSessionToDirect(&session);

    commands::Command command;

    // GET_STATUS
    SendCommand(commands::SessionCommand::GET_STATUS, &session, &command);
    // FULL_ASCII was set at the SWITCH_COMPOSITION_MODE testcase.
    EXPECT_EQ(command.output().mode(), commands::DIRECT);

    // SWITCH_COMPOSITION_MODE
    SwitchCompositionMode(commands::HIRAGANA, &session);

    // GET_STATUS
    SendCommand(commands::SessionCommand::GET_STATUS, &session, &command);
    // FULL_ASCII was set at the SWITCH_COMPOSITION_MODE testcase.
    EXPECT_EQ(command.output().mode(), commands::HIRAGANA);

    SendKey("a", &session, &command);
    EXPECT_SINGLE_SEGMENT("あ", command);

    // GET_STATUS
    SendCommand(commands::SessionCommand::GET_STATUS, &session, &command);
    // FULL_ASCII was set at the SWITCH_COMPOSITION_MODE testcase.
    EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
  }
}

TEST_F(SessionTest, SwitchCompositionModeWithCandidateList) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  {
    Session session(engine);
    InitSessionToPrecomposition(&session);

    // Enable zero query suggest.
    commands::Request request;
    SetupZeroQuerySuggestionReady(true, &session, &request, converter.get());

    commands::Command command;
    session.Commit(&command);
    EXPECT_EQ(command.output().result().value(), "GOOGLE");
    EXPECT_EQ(GetComposition(command), "");

    EXPECT_TRUE(command.output().has_all_candidate_words());
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);

    // SWITCH_COMPOSITION_MODE
    command.Clear();
    EXPECT_TRUE(
        SwitchCompositionModeCommand(commands::FULL_ASCII, &session, &command));

    // FULL_ASCII was set at the SWITCH_COMPOSITION_MODE testcase.
    EXPECT_EQ(command.output().mode(), commands::FULL_ASCII);
    EXPECT_TRUE(command.output().has_all_candidate_words());
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  }

  {
    Session session(engine);
    InitSessionToPrecomposition(&session);

    {
      // Set up a mock conversion result.
      Segments segments;
      Segment* segment;
      segment = segments.add_segment();
      segment->set_key("");
      segment->add_candidate()->value = "google";
      EXPECT_CALL(*converter, StartPrediction(_, _))
          .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    }
    // Type "g".
    commands::Command command;
    InsertCharacterChars("g", &session, &command);

    EXPECT_TRUE(command.output().has_all_candidate_words());
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);

    // SWITCH_COMPOSITION_MODE
    command.Clear();
    EXPECT_TRUE(
        SwitchCompositionModeCommand(commands::FULL_ASCII, &session, &command));

    // FULL_ASCII was set at the SWITCH_COMPOSITION_MODE testcase.
    EXPECT_EQ(command.output().mode(), commands::FULL_ASCII);
    EXPECT_TRUE(command.output().has_all_candidate_words());
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  }
}

TEST_F(SessionTest, RevertComposition) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  // Issue#2237323
  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  InsertCharacterChars("aiueo", &session, &command);
  const ConversionRequest request = CreateConversionRequest(session);
  Segments segments;
  SetAiueo(&segments);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.Convert(&command);

  // REVERT
  SendCommand(commands::SessionCommand::REVERT, &session, &command);
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_candidate_window());

  SendKey("a", &session, &command);
  EXPECT_SINGLE_SEGMENT("あ", command);
}

TEST_F(SessionTest, CompositionMode) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  EXPECT_TRUE(session.CompositionModeHalfASCII(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().mode(), mozc::commands::HALF_ASCII);

  SendKey("a", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).key(), "a");

  command.Clear();
  session.Commit(&command);

  // Input mode remains even after submission.
  command.Clear();
  session.GetStatus(&command);
  EXPECT_EQ(command.output().mode(), mozc::commands::HALF_ASCII);
}

TEST_F(SessionTest, SelectCandidate) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  const ConversionRequest request = CreateConversionRequest(session);
  Segments segments;
  SetAiueo(&segments);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.Convert(&command);

  command.Clear();
  session.ConvertNext(&command);

  SetSendCommandCommand(commands::SessionCommand::SELECT_CANDIDATE, &command);
  command.mutable_input()->mutable_command()->set_id(
      -(transliteration::HALF_KATAKANA + 1));
  session.SendCommand(&command);
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("ｱｲｳｴｵ", command);
  EXPECT_FALSE(command.output().has_candidate_window());
}

TEST_F(SessionTest, HighlightCandidate) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  const ConversionRequest request = CreateConversionRequest(session);
  Segments segments;
  SetAiueo(&segments);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.Convert(&command);

  command.Clear();
  session.ConvertNext(&command);
  EXPECT_SINGLE_SEGMENT("アイウエオ", command);

  SetSendCommandCommand(commands::SessionCommand::HIGHLIGHT_CANDIDATE,
                        &command);
  command.mutable_input()->mutable_command()->set_id(
      -(transliteration::HALF_KATAKANA + 1));
  session.SendCommand(&command);
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_SINGLE_SEGMENT("ｱｲｳｴｵ", command);
  EXPECT_TRUE(command.output().has_candidate_window());
}

TEST_F(SessionTest, Conversion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  const ConversionRequest request = CreateConversionRequest(session);
  Segments segments;
  SetAiueo(&segments);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  EXPECT_SINGLE_SEGMENT_AND_KEY("あいうえお", "あいうえお", command);

  command.Clear();
  session.Convert(&command);

  command.Clear();
  session.ConvertNext(&command);

  std::string key;
  for (int i = 0; i < command.output().preedit().segment_size(); ++i) {
    EXPECT_TRUE(command.output().preedit().segment(i).has_value());
    EXPECT_TRUE(command.output().preedit().segment(i).has_key());
    key += command.output().preedit().segment(i).key();
  }
  EXPECT_EQ(key, "あいうえお");
}

TEST_F(SessionTest,
       InitialConversionCanOpenCandidateWindowWithoutMovingCandidate) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_session_keymap(config::Config::MSIME);
  config.set_use_live_conversion(false);
  config.set_show_candidate_window_on_initial_conversion(true);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  const ConversionRequest request = CreateConversionRequest(session);
  Segments segments;
  SetAiueo(&segments);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::SPACE, &session, &command));

  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_SINGLE_SEGMENT("あいうえお", command);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().category(),
            commands::CONVERSION);
  ASSERT_TRUE(command.output().candidate_window().has_focused_index());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);

  Mock::VerifyAndClearExpectations(converter.get());

  command.Clear();
  ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::SPACE, &session, &command));

  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_SINGLE_SEGMENT("アイウエオ", command);
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_TRUE(command.output().candidate_window().has_focused_index());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 1);
}

TEST_F(SessionTest,
       InitialConversionCanOpenCandidateWindowForNonSpaceConvertCommand) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_session_keymap(config::Config::MSIME);
  config.set_use_live_conversion(false);
  config.set_show_candidate_window_on_initial_conversion(true);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  const ConversionRequest request = CreateConversionRequest(session);
  Segments segments;
  SetAiueo(&segments);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  command.mutable_input()->set_type(commands::Input::SEND_KEY);
  command.mutable_input()->mutable_key()->set_key_code('x');
  ASSERT_TRUE(session.Convert(&command));

  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_SINGLE_SEGMENT("あいうえお", command);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().category(), commands::CONVERSION);
  ASSERT_TRUE(command.output().candidate_window().has_focused_index());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
}

TEST_F(SessionTest, InitialConversionOptionCanBeDisabled) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_session_keymap(config::Config::MSIME);
  config.set_use_live_conversion(false);
  config.set_show_candidate_window_on_initial_conversion(false);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  const ConversionRequest request = CreateConversionRequest(session);
  Segments segments;
  SetAiueo(&segments);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::SPACE, &session, &command));

  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_SINGLE_SEGMENT("あいうえお", command);
  EXPECT_FALSE(command.output().has_candidate_window());
}

// Live conversion on, Space on the reading converts it with the list open,
// the first chosen, whatever the initial-conversion option says.
TEST_F(SessionTest, LiveSpaceOnTheReadingOpensTheList) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_session_keymap(config::Config::MSIME);
  config.set_use_live_conversion(true);
  config.set_show_candidate_window_on_initial_conversion(true);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  const ConversionRequest request = CreateConversionRequest(session);
  Segments segments;
  SetAiueo(&segments);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::SPACE, &session, &command));

  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_SINGLE_SEGMENT("あいうえお", command);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
}

TEST_F(SessionTest, SegmentWidthShrink) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  const ConversionRequest request = CreateConversionRequest(session);
  Segments segments;
  SetAiueo(&segments);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.Convert(&command);

  command.Clear();
  session.SegmentWidthShrink(&command);

  command.Clear();
  session.SegmentWidthShrink(&command);
}

TEST_F(SessionTest, ConvertPrev) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  const ConversionRequest request = CreateConversionRequest(session);
  Segments segments;
  SetAiueo(&segments);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.Convert(&command);

  command.Clear();
  session.ConvertNext(&command);

  command.Clear();
  session.ConvertPrev(&command);

  command.Clear();
  session.ConvertPrev(&command);
}

TEST_F(SessionTest, ResetFocusedSegmentAfterCommit) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("watasinonamaehanakanodesu", &session, &command);
  // "わたしのなまえはなかのです[]"

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("わたしの");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->value = "私の";
  candidate = segment->add_candidate();
  candidate->value = "わたしの";
  candidate = segment->add_candidate();
  candidate->value = "渡しの";

  segment = segments.add_segment();
  segment->set_key("なまえは");
  candidate = segment->add_candidate();
  candidate->value = "名前は";
  candidate = segment->add_candidate();
  candidate->value = "ナマエは";

  segment = segments.add_segment();
  segment->set_key("なかのです");
  candidate = segment->add_candidate();
  candidate->value = "中野です";
  candidate = segment->add_candidate();
  candidate->value = "なかのです";
  const ConversionRequest request1 = CreateConversionRequest(session);
  FillT13Ns(request1, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.Convert(&command);
  EXPECT_TRUE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());
  // "[私の]名前は中野です"
  command.Clear();
  session.SegmentFocusRight(&command);
  EXPECT_TRUE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());
  // "私の[名前は]中野です"
  command.Clear();
  session.SegmentFocusRight(&command);
  EXPECT_TRUE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());
  // "私の名前は[中野です]"

  command.Clear();
  session.ConvertNext(&command);
  EXPECT_EQ(command.output().candidate_window().focused_index(), 1);
  EXPECT_TRUE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());
  // "私の名前は[中のです]"

  command.Clear();
  session.ConvertNext(&command);
  // The kinds of characters are not in the list: after the last, the first.
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
  EXPECT_TRUE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());
  // "私の名前は[中野です]"

  command.Clear();
  session.Commit(&command);
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_TRUE(command.output().has_result());
  // "私の名前はなかのです[]"
  Mock::VerifyAndClearExpectations(converter.get());

  InsertCharacterChars("a", &session, &command);

  segments.Clear();
  segment = segments.add_segment();
  segment->set_key("あ");
  candidate = segment->add_candidate();
  candidate->value = "阿";
  candidate = segment->add_candidate();
  candidate->value = "亜";

  const ConversionRequest request2 = CreateConversionRequest(session);
  FillT13Ns(request2, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  // "あ[]"

  command.Clear();
  session.Convert(&command);
  // "[阿]"

  command.Clear();
  // If the forcused_segment_ was not reset, this raises segmentation fault.
  session.ConvertNext(&command);
  // "[亜]"
}

TEST_F(SessionTest, ResetFocusedSegmentAfterCancel) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("ai", &session, &command);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("あい");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->value = "愛";
  candidate = segment->add_candidate();
  candidate->value = "相";
  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  // "あい[]"

  command.Clear();
  session.Convert(&command);
  // "[愛]"
  Mock::VerifyAndClearExpectations(converter.get());

  segments.Clear();
  segment = segments.add_segment();
  segment->set_key("あ");
  candidate = segment->add_candidate();
  candidate->value = "あ";
  segment = segments.add_segment();
  segment->set_key("い");
  candidate = segment->add_candidate();
  candidate->value = "い";
  candidate = segment->add_candidate();
  candidate->value = "位";
  EXPECT_CALL(*converter, ResizeSegment(_, _, _, _))
      .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));

  command.Clear();
  session.SegmentWidthShrink(&command);
  // "[あ]い"
  Mock::VerifyAndClearExpectations(converter.get());

  segment = segments.mutable_segment(0);
  segment->set_segment_type(Segment::FIXED_VALUE);
  EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
      .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));

  command.Clear();
  session.SegmentFocusRight(&command);
  // "あ[い]"

  command.Clear();
  session.ConvertNext(&command);
  // "あ[位]"

  command.Clear();
  session.ConvertCancel(&command);
  // "あい[]"
  Mock::VerifyAndClearExpectations(converter.get());

  segments.Clear();
  segment = segments.add_segment();
  segment->set_key("あい");
  candidate = segment->add_candidate();
  candidate->value = "愛";
  candidate = segment->add_candidate();
  candidate->value = "相";
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.Convert(&command);
  // "[愛]"

  command.Clear();
  // If the forcused_segment_ was not reset, this raises segmentation fault.
  session.Convert(&command);
  // "[相]"
}

TEST_F(SessionTest, KeepFixedCandidateAfterSegmentWidthExpand) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  // Issue#1271099
  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("bariniryokouniitta", &session, &command);
  // "ばりにりょこうにいった[]"

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("ばりに");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->value = "バリに";
  candidate = segment->add_candidate();
  candidate->value = "針に";

  segment = segments.add_segment();
  segment->set_key("りょこうに");
  candidate = segment->add_candidate();
  candidate->value = "旅行に";

  segment = segments.add_segment();
  segment->set_key("いった");
  candidate = segment->add_candidate();
  candidate->value = "行った";

  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.Convert(&command);
  // ex. "[バリに]旅行に行った"
  EXPECT_EQ(GetComposition(command), "バリに旅行に行った");
  command.Clear();
  session.ConvertNext(&command);
  // ex. "[針に]旅行に行った"
  const std::string first_segment =
      command.output().preedit().segment(0).value();

  segment = segments.mutable_segment(0);
  segment->set_segment_type(Segment::FIXED_VALUE);
  segment->move_candidate(1, 0);
  EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
      .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));

  command.Clear();
  session.SegmentFocusRight(&command);
  // ex. "針に[旅行に]行った"
  // Make sure the first segment (i.e. "針に" in the above case) remains
  // after moving the focused segment right.
  EXPECT_EQ(command.output().preedit().segment(0).value(), first_segment);

  segment = segments.mutable_segment(1);
  segment->set_key("りょこうにい");
  candidate = segment->mutable_candidate(0);
  candidate->value = "旅行に行";

  segment = segments.mutable_segment(2);
  segment->set_key("った");
  candidate = segment->mutable_candidate(0);
  candidate->value = "った";

  EXPECT_CALL(*converter, ResizeSegment(_, _, _, _))
      .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));

  command.Clear();
  session.SegmentWidthExpand(&command);
  // ex. "針に[旅行に行]った"

  // Make sure the first segment (i.e. "針に" in the above case) remains
  // after expanding the focused segment.
  EXPECT_EQ(command.output().preedit().segment(0).value(), first_segment);
}

TEST_F(SessionTest, CommitSegment) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  // Issue#1560608
  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("watasinonamae", &session, &command);
  // "わたしのなまえ[]"

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("わたしの");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->value = "私の";
  candidate = segment->add_candidate();
  candidate->value = "わたしの";
  candidate = segment->add_candidate();
  candidate->value = "渡しの";

  segment = segments.add_segment();
  segment->set_key("なまえ");
  candidate = segment->add_candidate();
  candidate->value = "名前";

  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.Convert(&command);
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
  // "[私の]名前"

  command.Clear();
  session.ConvertNext(&command);
  EXPECT_EQ(command.output().candidate_window().focused_index(), 1);
  // "[わたしの]名前"

  command.Clear();
  session.ConvertNext(&command);
  // "[渡しの]名前" showing a candidate window
  EXPECT_EQ(command.output().candidate_window().focused_index(), 2);

  segment = segments.mutable_segment(0);
  segment->set_segment_type(Segment::FIXED_VALUE);
  segment->move_candidate(2, 0);

  EXPECT_CALL(*converter, CommitSegments(_, _))
      .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));

  command.Clear();
  session.CommitSegment(&command);
  // "渡しの" + "[名前]"
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
}

TEST_F(SessionTest, CommitSegmentAt2ndSegment) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("watasinohaha", &session, &command);
  // "わたしのはは[]"

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("わたしの");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->value = "私の";
  segment = segments.add_segment();
  segment->set_key("はは");
  candidate = segment->add_candidate();
  candidate->value = "母";

  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.Convert(&command);
  // "[私の]母"

  command.Clear();
  session.SegmentFocusRight(&command);
  // "私の[母]"

  segment->set_segment_type(Segment::FIXED_VALUE);
  segment->move_candidate(1, 0);
  EXPECT_CALL(*converter, CommitSegments(_, _))
      .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));

  command.Clear();
  session.CommitSegment(&command);
  // "私の" + "[母]"

  segment->set_key("は");
  candidate->value = "葉";
  segment = segments.add_segment();
  segment->set_key("は");
  candidate = segment->add_candidate();
  candidate->value = "は";
  segments.pop_front_segment();
  EXPECT_CALL(*converter, ResizeSegment(_, _, _, _))
      .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));

  command.Clear();
  session.SegmentWidthShrink(&command);
  // "私の" + "[葉]は"
  EXPECT_EQ(command.output().preedit().segment_size(), 2);
}

TEST_F(SessionTest, Transliterations) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  InsertCharacterChars("jishin", &session, &command);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("じしん");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->value = "自信";
  candidate = segment->add_candidate();
  candidate->value = "自身";

  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.Convert(&command);

  command.Clear();
  session.ConvertNext(&command);

  command.Clear();
  session.TranslateHalfASCII(&command);
  EXPECT_SINGLE_SEGMENT("jishin", command);

  command.Clear();
  session.TranslateHalfASCII(&command);
  EXPECT_SINGLE_SEGMENT("JISHIN", command);

  command.Clear();
  session.TranslateHalfASCII(&command);
  EXPECT_SINGLE_SEGMENT("Jishin", command);

  command.Clear();
  session.TranslateHalfASCII(&command);
  EXPECT_SINGLE_SEGMENT("jishin", command);
}

TEST_F(SessionTest, TransliterationOfNegativeNumber) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  InsertCharacterChars("-255", &session, &command);
  // "－" (U+FF0D) is used as a minus sign in Windows.
  EXPECT_TRUE(EnsureSingleSegment("−255", command) ||  // "−" is U+2212
              EnsureSingleSegment("－255", command));  // "－" is U+FF0D

  command.Clear();
  session.TranslateHalfASCII(&command);
  EXPECT_SINGLE_SEGMENT("-255", command);
}

TEST_F(SessionTest, ConvertToTransliteration) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  InsertCharacterChars("jishin", &session, &command);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("じしん");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->value = "自信";
  candidate = segment->add_candidate();
  candidate->value = "自身";

  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.ConvertToHalfASCII(&command);
  EXPECT_SINGLE_SEGMENT("jishin", command);

  command.Clear();
  session.ConvertToHalfASCII(&command);
  EXPECT_SINGLE_SEGMENT("JISHIN", command);

  command.Clear();
  session.ConvertToHalfASCII(&command);
  EXPECT_SINGLE_SEGMENT("Jishin", command);

  command.Clear();
  session.ConvertToHalfASCII(&command);
  EXPECT_SINGLE_SEGMENT("jishin", command);
}

TEST_F(SessionTest, ConvertToTransliterationOfNegativeNumber) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  InsertCharacterChars("-789", &session, &command);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("−７８９");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->value = "−７８９";

  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.ConvertToHalfASCII(&command);
  EXPECT_SINGLE_SEGMENT("-789", command);

  command.Clear();
  session.ConvertToHalfASCII(&command);
  EXPECT_SINGLE_SEGMENT("-789", command);
}

TEST_F(SessionTest, ConvertToTransliterationWithMultipleSegments) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("like", &session, &command);

  Segments segments;
  SetLike(&segments);
  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  // Convert
  command.Clear();
  session.Convert(&command);
  {  // Check the conversion #1
    const commands::Output& output = command.output();
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 2);
    EXPECT_EQ(conversion.segment(0).value(), "ぃ");
    EXPECT_EQ(conversion.segment(1).value(), "家");
  }

  // TranslateHalfASCII
  command.Clear();
  session.TranslateHalfASCII(&command);
  {  // Check the conversion #2
    const commands::Output& output = command.output();
    EXPECT_FALSE(output.has_result());
    EXPECT_TRUE(output.has_preedit());
    EXPECT_FALSE(output.has_candidate_window());

    const commands::Preedit& conversion = output.preedit();
    EXPECT_EQ(conversion.segment_size(), 2);
    EXPECT_EQ(conversion.segment(0).value(), "li");
  }
}

TEST_F(SessionTest, ConvertToHalfWidth) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  InsertCharacterChars("abc", &session, &command);

  Segments segments;
  {  // Initialize segments.
    Segment* segment = segments.add_segment();
    segment->set_key("あｂｃ");
    segment->add_candidate()->value = "あべし";
  }
  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.ConvertToHalfWidth(&command);
  EXPECT_SINGLE_SEGMENT("ｱbc", command);

  command.Clear();
  session.ConvertToFullASCII(&command);
  // The output is "ａｂｃ".

  command.Clear();
  session.ConvertToHalfWidth(&command);
  EXPECT_SINGLE_SEGMENT("abc", command);
}

TEST_F(SessionTest, ConvertConsonantsToFullAlphanumeric) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  InsertCharacterChars("dvd", &session, &command);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("ｄｖｄ");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->value = "DVD";
  candidate = segment->add_candidate();
  candidate->value = "dvd";

  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.ConvertToFullASCII(&command);
  EXPECT_SINGLE_SEGMENT("ｄｖｄ", command);

  command.Clear();
  session.ConvertToFullASCII(&command);
  EXPECT_SINGLE_SEGMENT("ＤＶＤ", command);

  command.Clear();
  session.ConvertToFullASCII(&command);
  EXPECT_SINGLE_SEGMENT("Ｄｖｄ", command);

  command.Clear();
  session.ConvertToFullASCII(&command);
  EXPECT_SINGLE_SEGMENT("ｄｖｄ", command);
}

TEST_F(SessionTest, ConvertConsonantsToFullAlphanumericWithoutCascadingWindow) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);

  config::Config config;
  config.set_use_cascading_window(false);
  session.SetConfig(config);

  commands::Command command;
  InitSessionToPrecomposition(&session);
  InsertCharacterChars("dvd", &session, &command);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("ｄｖｄ");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->value = "DVD";
  candidate = segment->add_candidate();
  candidate->value = "dvd";

  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.ConvertToFullASCII(&command);
  EXPECT_SINGLE_SEGMENT("ｄｖｄ", command);

  command.Clear();
  session.ConvertToFullASCII(&command);
  EXPECT_SINGLE_SEGMENT("ＤＶＤ", command);

  command.Clear();
  session.ConvertToFullASCII(&command);
  EXPECT_SINGLE_SEGMENT("Ｄｖｄ", command);

  command.Clear();
  session.ConvertToFullASCII(&command);
  EXPECT_SINGLE_SEGMENT("ｄｖｄ", command);
}

// Convert input string to Hiragana, Katakana, and Half Katakana
TEST_F(SessionTest, SwitchKanaType) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  {  // From composition mode.
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;
    InsertCharacterChars("abc", &session, &command);

    Segments segments;
    {  // Initialize segments.
      Segment* segment = segments.add_segment();
      segment->set_key("あｂｃ");
      segment->add_candidate()->value = "あべし";
    }

    const ConversionRequest request = CreateConversionRequest(session);
    FillT13Ns(request, &segments);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

    command.Clear();
    session.SwitchKanaType(&command);
    EXPECT_SINGLE_SEGMENT("アｂｃ", command);

    command.Clear();
    session.SwitchKanaType(&command);
    EXPECT_SINGLE_SEGMENT("ｱbc", command);

    command.Clear();
    session.SwitchKanaType(&command);
    EXPECT_SINGLE_SEGMENT("あｂｃ", command);

    command.Clear();
    session.SwitchKanaType(&command);
    EXPECT_SINGLE_SEGMENT("アｂｃ", command);

    Mock::VerifyAndClearExpectations(converter.get());
  }

  {  // From conversion mode.
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;
    InsertCharacterChars("kanji", &session, &command);

    Segments segments;
    {  // Initialize segments.
      Segment* segment = segments.add_segment();
      segment->set_key("かんじ");
      segment->add_candidate()->value = "漢字";
    }

    const ConversionRequest request = CreateConversionRequest(session);
    FillT13Ns(request, &segments);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

    command.Clear();
    session.Convert(&command);
    EXPECT_SINGLE_SEGMENT("漢字", command);

    command.Clear();
    session.SwitchKanaType(&command);
    EXPECT_SINGLE_SEGMENT("かんじ", command);

    command.Clear();
    session.SwitchKanaType(&command);
    EXPECT_SINGLE_SEGMENT("カンジ", command);

    command.Clear();
    session.SwitchKanaType(&command);
    EXPECT_SINGLE_SEGMENT("ｶﾝｼﾞ", command);

    command.Clear();
    session.SwitchKanaType(&command);
    EXPECT_SINGLE_SEGMENT("かんじ", command);

    Mock::VerifyAndClearExpectations(converter.get());
  }
}

// Rotate input mode among Hiragana, Katakana, and Half Katakana
TEST_F(SessionTest, CompositionModeSwitchKanaType) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  // HIRAGANA
  InsertCharacterChars("a", &session, &command);
  EXPECT_EQ(GetComposition(command), "あ");
  EXPECT_TRUE(command.output().has_mode());
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);

  // HIRAGANA to FULL_KATAKANA
  command.Clear();
  session.Commit(&command);
  command.Clear();
  session.CompositionModeSwitchKanaType(&command);
  InsertCharacterChars("a", &session, &command);
  EXPECT_EQ(GetComposition(command), "ア");
  EXPECT_TRUE(command.output().has_mode());
  EXPECT_EQ(command.output().mode(), commands::FULL_KATAKANA);

  // FULL_KATRAKANA to HALF_KATAKANA
  command.Clear();
  session.Commit(&command);
  command.Clear();
  session.CompositionModeSwitchKanaType(&command);
  InsertCharacterChars("a", &session, &command);
  EXPECT_EQ(GetComposition(command), "ｱ");
  EXPECT_TRUE(command.output().has_mode());
  EXPECT_EQ(command.output().mode(), commands::HALF_KATAKANA);

  // HALF_KATAKANA to HIRAGANA
  command.Clear();
  session.Commit(&command);
  command.Clear();
  session.CompositionModeSwitchKanaType(&command);
  InsertCharacterChars("a", &session, &command);
  EXPECT_EQ(GetComposition(command), "あ");
  EXPECT_TRUE(command.output().has_mode());
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);

  // To Half ASCII mode.
  command.Clear();
  session.Commit(&command);
  command.Clear();
  session.CompositionModeHalfASCII(&command);
  InsertCharacterChars("a", &session, &command);
  EXPECT_EQ(GetComposition(command), "a");
  EXPECT_TRUE(command.output().has_mode());
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

  // HALF_ASCII to HALF_ASCII
  command.Clear();
  session.Commit(&command);
  command.Clear();
  session.CompositionModeSwitchKanaType(&command);
  InsertCharacterChars("a", &session, &command);
  EXPECT_EQ(GetComposition(command), "a");
  EXPECT_TRUE(command.output().has_mode());
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

  // To Full ASCII mode.
  command.Clear();
  session.Commit(&command);
  command.Clear();
  session.CompositionModeFullASCII(&command);
  InsertCharacterChars("a", &session, &command);
  EXPECT_EQ(GetComposition(command), "ａ");
  EXPECT_TRUE(command.output().has_mode());
  EXPECT_EQ(command.output().mode(), commands::FULL_ASCII);

  // FULL_ASCII to FULL_ASCII
  command.Clear();
  session.Commit(&command);
  command.Clear();
  session.CompositionModeSwitchKanaType(&command);
  InsertCharacterChars("a", &session, &command);
  EXPECT_EQ(GetComposition(command), "ａ");
  EXPECT_TRUE(command.output().has_mode());
  EXPECT_EQ(command.output().mode(), commands::FULL_ASCII);
}

TEST_F(SessionTest, TranslateHalfWidth) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  InsertCharacterChars("abc", &session, &command);

  command.Clear();
  session.TranslateHalfWidth(&command);
  EXPECT_SINGLE_SEGMENT("ｱbc", command);

  command.Clear();
  session.TranslateFullASCII(&command);
  EXPECT_SINGLE_SEGMENT("ａｂｃ", command);

  command.Clear();
  session.TranslateHalfWidth(&command);
  EXPECT_SINGLE_SEGMENT("abc", command);
}

TEST_F(SessionTest, UpdatePreferences) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  Segments segments;
  SetAiueo(&segments);

  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));

  SetSendKeyCommand("SPACE", &command);
  command.mutable_input()->mutable_config()->set_use_cascading_window(false);
  session.SendKey(&command);
  SetSendKeyCommand("SPACE", &command);
  session.SendKey(&command);

  const size_t no_cascading_cand_size =
      command.output().candidate_window().candidate_size();

  command.Clear();
  session.ConvertCancel(&command);

  SetSendKeyCommand("SPACE", &command);
  command.mutable_input()->mutable_config()->set_use_cascading_window(true);
  session.SendKey(&command);
  SetSendKeyCommand("SPACE", &command);
  session.SendKey(&command);

  const size_t cascading_cand_size =
      command.output().candidate_window().candidate_size();

#if defined(__linux__) || defined(__wasm__)
  EXPECT_EQ(cascading_cand_size, no_cascading_cand_size);
#else   // __linux__ || __wasm__
  EXPECT_GT(no_cascading_cand_size, cascading_cand_size);
#endif  // __linux__ || __wasm__

  command.Clear();
  session.ConvertCancel(&command);

  // On MS-IME keymap, EISU key does nothing.
  SetSendKeyCommand("EISU", &command);
  command.mutable_input()->mutable_config()->set_session_keymap(
      config::Config::MSIME);
  session.SendKey(&command);
  EXPECT_EQ(command.output().status().mode(), commands::HALF_ASCII);
  EXPECT_EQ(command.output().status().comeback_mode(), commands::HALF_ASCII);

  // On KOTOERI keymap, EISU key does "ToggleAlphanumericMode".
  SetSendKeyCommand("EISU", &command);
  command.mutable_input()->mutable_config()->set_session_keymap(
      config::Config::KOTOERI);
  session.SendKey(&command);
  EXPECT_EQ(command.output().status().mode(), commands::HIRAGANA);
  EXPECT_EQ(command.output().status().comeback_mode(), commands::HIRAGANA);
}

TEST_F(SessionTest,
       CommitAfterConvertCancelMarksHiraganaPreeditAsReranked) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterString("きょう", "abc", &session, &command);

  Segments conversion_segments;
  Segment* segment = conversion_segments.add_segment();
  segment->set_key("きょう");
  AddCandidate("きょう", "今日", segment);
  AddCandidate("きょう", "きょう", segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(conversion_segments), Return(true)));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

  command.Clear();
  ASSERT_TRUE(session.ConvertCancel(&command));
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);

  Segments committed_segments;
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(Invoke([&committed_segments](
                           const ConversionRequest&,
                           Segments* segments) {
        committed_segments = *segments;
      }));

  command.Clear();
  ASSERT_TRUE(session.Commit(&command));

  ASSERT_EQ(committed_segments.conversion_segments_size(), 1);
  const Segment& committed_segment = committed_segments.conversion_segment(0);
  ASSERT_EQ(committed_segment.candidates_size(), 1);
  EXPECT_EQ(committed_segment.key(), "きょう");
  EXPECT_EQ(committed_segment.candidate(0).key, "きょう");
  EXPECT_EQ(committed_segment.candidate(0).value, "きょう");
  EXPECT_NE(committed_segment.candidate(0).attributes &
                converter::Attribute::RERANKED,
            0);
}

TEST_F(SessionTest,
       IMEOffAfterConvertCancelMarksHiraganaPreeditAsReranked) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterString("きょう", "abc", &session, &command);

  Segments conversion_segments;
  Segment* segment = conversion_segments.add_segment();
  segment->set_key("きょう");
  AddCandidate("きょう", "今日", segment);
  AddCandidate("きょう", "きょう", segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(conversion_segments), Return(true)));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

  command.Clear();
  ASSERT_TRUE(session.ConvertCancel(&command));
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);

  Segments committed_segments;
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(Invoke([&committed_segments](
                           const ConversionRequest&,
                           Segments* segments) {
        committed_segments = *segments;
      }));

  command.Clear();
  ASSERT_TRUE(session.IMEOff(&command));
  EXPECT_EQ(session.context().state(), ImeContext::DIRECT);

  ASSERT_EQ(committed_segments.conversion_segments_size(), 1);
  const Segment& committed_segment = committed_segments.conversion_segment(0);
  ASSERT_EQ(committed_segment.candidates_size(), 1);
  EXPECT_EQ(committed_segment.key(), "きょう");
  EXPECT_EQ(committed_segment.candidate(0).key, "きょう");
  EXPECT_EQ(committed_segment.candidate(0).value, "きょう");
  EXPECT_NE(committed_segment.candidate(0).attributes &
                converter::Attribute::RERANKED,
            0);
}

TEST_F(SessionTest,
       MakeSureIMEOffAfterConvertCancelMarksHiraganaPreeditAsReranked) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterString("きょう", "abc", &session, &command);

  Segments conversion_segments;
  Segment* segment = conversion_segments.add_segment();
  segment->set_key("きょう");
  AddCandidate("きょう", "今日", segment);
  AddCandidate("きょう", "きょう", segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(conversion_segments), Return(true)));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

  command.Clear();
  ASSERT_TRUE(session.ConvertCancel(&command));
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);

  Segments committed_segments;
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(Invoke([&committed_segments](
                           const ConversionRequest&,
                           Segments* segments) {
        committed_segments = *segments;
      }));

  command.Clear();
  ASSERT_TRUE(session.MakeSureIMEOff(&command));
  EXPECT_EQ(session.context().state(), ImeContext::DIRECT);

  ASSERT_EQ(committed_segments.conversion_segments_size(), 1);
  const Segment& committed_segment = committed_segments.conversion_segment(0);
  ASSERT_EQ(committed_segment.candidates_size(), 1);
  EXPECT_EQ(committed_segment.key(), "きょう");
  EXPECT_EQ(committed_segment.candidate(0).key, "きょう");
  EXPECT_EQ(committed_segment.candidate(0).value, "きょう");
  EXPECT_NE(committed_segment.candidate(0).attributes &
                converter::Attribute::RERANKED,
            0);
}

TEST_F(SessionTest,
       KeymapCommandSequenceCommitAndImeOffAfterConvertCancelMarksHiraganaPreeditAsReranked) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Composition\tCtrl Enter\tCommit|IMEOff\n",
      &session);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterString("きょう", "abc", &session, &command);

  Segments conversion_segments;
  Segment* segment = conversion_segments.add_segment();
  segment->set_key("きょう");
  AddCandidate("きょう", "今日", segment);
  AddCandidate("きょう", "きょう", segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(conversion_segments), Return(true)));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

  command.Clear();
  ASSERT_TRUE(session.ConvertCancel(&command));
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);

  Segments committed_segments;
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(Invoke([&committed_segments](
                           const ConversionRequest&,
                           Segments* segments) {
        committed_segments = *segments;
      }));

  command.Clear();
  ASSERT_TRUE(SendKey("Ctrl Enter", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT("きょう", command);
  EXPECT_EQ(session.context().state(), ImeContext::DIRECT);
  EXPECT_EQ(command.output().mode(), commands::DIRECT);

  ASSERT_EQ(committed_segments.conversion_segments_size(), 1);
  const Segment& committed_segment = committed_segments.conversion_segment(0);
  ASSERT_EQ(committed_segment.candidates_size(), 1);
  EXPECT_EQ(committed_segment.key(), "きょう");
  EXPECT_EQ(committed_segment.candidate(0).key, "きょう");
  EXPECT_EQ(committed_segment.candidate(0).value, "きょう");
  EXPECT_NE(committed_segment.candidate(0).attributes &
                converter::Attribute::RERANKED,
            0);
}

TEST_F(SessionTest,
       ConvertCancelWithActiveLiveConversionMarksHiraganaPreeditAsReranked) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterString("きょう", "abc", &session, &command);

  Segments conversion_segments;
  Segment* segment = conversion_segments.add_segment();
  segment->set_key("きょう");
  AddCandidate("きょう", "今日", segment);
  AddCandidate("きょう", "きょう", segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(conversion_segments), Return(true)));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);

  SessionTestPeer session_peer(session);
  session_peer.live_conversion_active_() = true;

  command.Clear();
  ASSERT_TRUE(session.ConvertCancel(&command));
  EXPECT_FALSE(session_peer.live_conversion_active_());

  Segments committed_segments;
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(Invoke([&committed_segments](
                           const ConversionRequest&,
                           Segments* segments) {
        committed_segments = *segments;
      }));

  command.Clear();
  ASSERT_TRUE(session.Commit(&command));

  ASSERT_EQ(committed_segments.conversion_segments_size(), 1);
  const Segment& committed_segment = committed_segments.conversion_segment(0);
  ASSERT_EQ(committed_segment.candidates_size(), 1);
  EXPECT_EQ(committed_segment.candidate(0).value, "きょう");
  EXPECT_NE(committed_segment.candidate(0).attributes &
                converter::Attribute::RERANKED,
            0);
}

TEST_F(SessionTest,
       CommitAfterOneCharacterConvertCancelDoesNotMarkPreeditAsReranked) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);

  Segments conversion_segments;
  Segment* segment = conversion_segments.add_segment();
  segment->set_key("あ");
  AddCandidate("あ", "亜", segment);
  AddCandidate("あ", "あ", segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(conversion_segments), Return(true)));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);

  command.Clear();
  ASSERT_TRUE(session.ConvertCancel(&command));

  Segments committed_segments;
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(Invoke([&committed_segments](
                           const ConversionRequest&,
                           Segments* segments) {
        committed_segments = *segments;
      }));

  command.Clear();
  ASSERT_TRUE(session.Commit(&command));

  ASSERT_EQ(committed_segments.conversion_segments_size(), 1);
  const Segment& committed_segment = committed_segments.conversion_segment(0);
  ASSERT_EQ(committed_segment.candidates_size(), 1);
  EXPECT_EQ(committed_segment.key(), "あ");
  EXPECT_EQ(committed_segment.candidate(0).value, "あ");
  EXPECT_EQ(committed_segment.candidate(0).attributes &
                converter::Attribute::RERANKED,
            0);
}

TEST_F(SessionTest,
       CommitAfterNonHiraganaConvertCancelDoesNotMarkPreeditAsReranked) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterString("キョウ", "abc", &session, &command);

  Segments conversion_segments;
  Segment* segment = conversion_segments.add_segment();
  segment->set_key("キョウ");
  AddCandidate("キョウ", "今日", segment);
  AddCandidate("キョウ", "キョウ", segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(conversion_segments), Return(true)));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);

  command.Clear();
  ASSERT_TRUE(session.ConvertCancel(&command));

  Segments committed_segments;
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(Invoke([&committed_segments](
                           const ConversionRequest&,
                           Segments* segments) {
        committed_segments = *segments;
      }));

  command.Clear();
  ASSERT_TRUE(session.Commit(&command));

  ASSERT_EQ(committed_segments.conversion_segments_size(), 1);
  const Segment& committed_segment = committed_segments.conversion_segment(0);
  ASSERT_EQ(committed_segment.candidates_size(), 1);
  EXPECT_EQ(committed_segment.key(), "キョウ");
  EXPECT_EQ(committed_segment.candidate(0).value, "キョウ");
  EXPECT_EQ(committed_segment.candidate(0).attributes &
                converter::Attribute::RERANKED,
            0);
}

TEST_F(SessionTest,
       CommitAfterEditedConvertCancelDoesNotMarkPreeditAsReranked) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterString("きょう", "abc", &session, &command);

  Segments conversion_segments;
  Segment* segment = conversion_segments.add_segment();
  segment->set_key("きょう");
  AddCandidate("きょう", "今日", segment);
  AddCandidate("きょう", "きょう", segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(conversion_segments), Return(true)));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));

  command.Clear();
  ASSERT_TRUE(session.ConvertCancel(&command));

  command.Clear();
  InsertCharacterString("う", "d", &session, &command);

  Segments committed_segments;
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(Invoke([&committed_segments](
                           const ConversionRequest&,
                           Segments* segments) {
        committed_segments = *segments;
      }));

  command.Clear();
  ASSERT_TRUE(session.Commit(&command));

  ASSERT_EQ(committed_segments.conversion_segments_size(), 1);
  const Segment& committed_segment = committed_segments.conversion_segment(0);
  ASSERT_EQ(committed_segment.candidates_size(), 1);
  EXPECT_EQ(committed_segment.candidate(0).value, "きょうう");
  EXPECT_EQ(committed_segment.candidate(0).attributes &
                converter::Attribute::RERANKED,
            0);
}

TEST_F(SessionTest,
       CommitPlainPreeditDoesNotMarkPreeditAsReranked) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterString("きょう", "abc", &session, &command);

  Segments committed_segments;
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(Invoke([&committed_segments](
                           const ConversionRequest&,
                           Segments* segments) {
        committed_segments = *segments;
      }));

  command.Clear();
  ASSERT_TRUE(session.Commit(&command));

  ASSERT_EQ(committed_segments.conversion_segments_size(), 1);
  const Segment& committed_segment = committed_segments.conversion_segment(0);
  ASSERT_EQ(committed_segment.candidates_size(), 1);
  EXPECT_EQ(committed_segment.candidate(0).value, "きょう");
  EXPECT_EQ(committed_segment.candidate(0).attributes &
                converter::Attribute::RERANKED,
            0);
}

TEST_F(SessionTest,
       DirectCommitPunctuationAfterConvertCancelMarksHiraganaPreeditAsReranked) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_auto_conversion(false);
  config.set_use_direct_commit(true);
  config.set_direct_commit_key(config::Config::DIRECT_COMMIT_KUTEN);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterString("きょう", "abc", &session, &command);

  Segments conversion_segments;
  Segment* segment = conversion_segments.add_segment();
  segment->set_key("きょう");
  AddCandidate("きょう", "今日", segment);
  AddCandidate("きょう", "きょう", segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(conversion_segments), Return(true)));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);

  command.Clear();
  ASSERT_TRUE(session.ConvertCancel(&command));
  ASSERT_EQ(session.context().state(), ImeContext::COMPOSITION);
  EXPECT_FALSE(session_peer.live_conversion_active_());

  Segments committed_segments;
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(Invoke([&committed_segments](
                           const ConversionRequest&,
                           Segments* segments) {
        committed_segments = *segments;
      }));

  command.Clear();
  InsertCharacterString("。", ".", &session, &command);

  EXPECT_RESULT("きょう。", command);
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);

  ASSERT_EQ(committed_segments.conversion_segments_size(), 1);
  const Segment& committed_segment = committed_segments.conversion_segment(0);
  ASSERT_EQ(committed_segment.candidates_size(), 1);
  EXPECT_EQ(committed_segment.key(), "きょう");
  EXPECT_EQ(committed_segment.candidate(0).key, "きょう");
  EXPECT_EQ(committed_segment.candidate(0).value, "きょう");
  EXPECT_NE(committed_segment.candidate(0).attributes &
                converter::Attribute::RERANKED,
            0);

  ASSERT_TRUE(session_peer.pending_direct_commit_learning_().pending);
  EXPECT_EQ(session_peer.pending_direct_commit_learning_().key, "きょう");
  EXPECT_EQ(session_peer.pending_direct_commit_learning_().value, "きょう");
  EXPECT_NE(session_peer.pending_direct_commit_learning_().revert_context,
            nullptr);
}

TEST_F(SessionTest,
       DirectCommitPunctuationAfterConvertCancelWithActiveLiveConversionCommitsRawHiragana) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_auto_conversion(false);
  config.set_use_direct_commit(true);
  config.set_direct_commit_key(config::Config::DIRECT_COMMIT_KUTEN);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterString("きょう", "abc", &session, &command);

  Segments conversion_segments;
  Segment* segment = conversion_segments.add_segment();
  segment->set_key("きょう");
  AddCandidate("きょう", "今日", segment);
  AddCandidate("きょう", "きょう", segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(conversion_segments), Return(true)));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);

  session_peer.live_conversion_active_() = true;
  session_peer.live_conversion_key_() = "きょう";
  session_peer.live_conversion_value_() = "今日";

  command.Clear();
  ASSERT_TRUE(session.ConvertCancel(&command));
  ASSERT_EQ(session.context().state(), ImeContext::COMPOSITION);

  Segments committed_segments;
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(Invoke([&committed_segments](
                           const ConversionRequest&,
                           Segments* segments) {
        committed_segments = *segments;
      }));

  command.Clear();
  InsertCharacterString("。", ".", &session, &command);

  EXPECT_RESULT("きょう。", command);
  EXPECT_FALSE(session_peer.live_conversion_active_());

  ASSERT_EQ(committed_segments.conversion_segments_size(), 1);
  const Segment& committed_segment = committed_segments.conversion_segment(0);
  ASSERT_EQ(committed_segment.candidates_size(), 1);
  EXPECT_EQ(committed_segment.candidate(0).value, "きょう");
  EXPECT_NE(committed_segment.candidate(0).attributes &
                converter::Attribute::RERANKED,
            0);
}

// Cancelling a conversion is an instruction to commit hiragana only until the
// next successful conversion.  Both ordinary conversion entry points must
// invalidate that instruction, independent of Zenz.
TEST_F(SessionTest, SuccessfulReconversionInvalidatesCanceledHiraganaChoice) {
  for (int without_history = 0; without_history < 2; ++without_history) {
    SCOPED_TRACE(without_history);
    MockEngine engine;
    std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
    Session session(engine);
    InitSessionToPrecomposition(&session);
    SessionTestPeer peer(session);

    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(false);
    session.SetConfig(config);

    commands::Command command;
    InsertCharacterString("あい", "ai", &session, &command);
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key("あい");
    AddCandidate("あい", "愛", segment);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .Times(2)
        .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));

    command.Clear();
    ASSERT_TRUE(session.Convert(&command));
    command.Clear();
    ASSERT_TRUE(session.ConvertCancel(&command));
    ASSERT_TRUE(peer.pending_reranked_preedit_commit_after_convert_cancel_());

    command.Clear();
    if (without_history) {
      ASSERT_TRUE(session.ConvertWithoutHistory(&command));
    } else {
      ASSERT_TRUE(session.Convert(&command));
    }
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
    EXPECT_FALSE(peer.pending_reranked_preedit_commit_after_convert_cancel_());
  }
}

TEST_F(SessionTest,
       DirectCommitPunctuationAfterConvertCancelLearningIsDiscardedByBackspace) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_auto_conversion(false);
  config.set_use_direct_commit(true);
  config.set_direct_commit_key(config::Config::DIRECT_COMMIT_KUTEN);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterString("きょう", "abc", &session, &command);

  Segments conversion_segments;
  Segment* segment = conversion_segments.add_segment();
  segment->set_key("きょう");
  AddCandidate("きょう", "今日", segment);
  AddCandidate("きょう", "きょう", segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(conversion_segments), Return(true)));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));

  command.Clear();
  ASSERT_TRUE(session.ConvertCancel(&command));

  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(Invoke([](const ConversionRequest&, Segments*) {}));

  command.Clear();
  InsertCharacterString("。", ".", &session, &command);

  ASSERT_TRUE(session_peer.pending_direct_commit_learning_().pending);

  command.Clear();
  ASSERT_TRUE(session.Backspace(&command));

  EXPECT_FALSE(session_peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest,
       OneCharacterDirectCommitPunctuationAfterConvertCancelDoesNotMarkPreeditAsReranked) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_auto_conversion(false);
  config.set_use_direct_commit(true);
  config.set_direct_commit_key(config::Config::DIRECT_COMMIT_KUTEN);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterString("あ", "a", &session, &command);

  Segments conversion_segments;
  Segment* segment = conversion_segments.add_segment();
  segment->set_key("あ");
  AddCandidate("あ", "亜", segment);
  AddCandidate("あ", "あ", segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(conversion_segments), Return(true)));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));

  command.Clear();
  ASSERT_TRUE(session.ConvertCancel(&command));

  EXPECT_CALL(*converter, FinishConversion(_, _)).Times(0);

  command.Clear();
  InsertCharacterString("。", ".", &session, &command);

  EXPECT_RESULT("あ。", command);
  EXPECT_FALSE(session_peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest,
       RomajiTablePunctuationAfterConvertCancelDoesNotDirectCommitOrLearn) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_auto_conversion(false);
  config.set_use_direct_commit(true);
  config.set_direct_commit_key(config::Config::DIRECT_COMMIT_KUTEN);
  session.SetConfig(config);

  auto table = std::make_shared<composer::Table>();
  table->InitializeWithRequestAndConfig(
      commands::Request::default_instance(),
      config::ConfigHandler::DefaultConfig());
  table->AddRule("v.", "…", "");
  session.SetTable(table);

  commands::Command command;
  InsertCharacterString("きょうv", "abcv", &session, &command);

  Segments conversion_segments;
  Segment* segment = conversion_segments.add_segment();
  segment->set_key("きょうv");
  AddCandidate("きょうv", "今日v", segment);
  AddCandidate("きょうv", "きょうv", segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(conversion_segments), Return(true)));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);

  command.Clear();
  ASSERT_TRUE(session.ConvertCancel(&command));
  ASSERT_EQ(session.context().state(), ImeContext::COMPOSITION);

  EXPECT_CALL(*converter, FinishConversion(_, _)).Times(0);

  command.Clear();
  ASSERT_TRUE(SendKey(".", &session, &command));

  EXPECT_PREEDIT("きょう…", command);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  EXPECT_FALSE(session_peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest, DirectCommitKeepsNumericPunctuationInComposition) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_auto_conversion(false);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(false);
  config.set_use_direct_commit(true);
  config.set_direct_commit_key(
      config::Config::DIRECT_COMMIT_KUTEN |
      config::Config::DIRECT_COMMIT_TOUTEN);

  for (const absl::string_view input : {"3.14", "1,000"}) {
    SCOPED_TRACE(input);

    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);

    auto table = std::make_shared<composer::Table>();
    table->InitializeWithRequestAndConfig(
        commands::Request::default_instance(), config);
    session.SetTable(table);

    commands::Command command;
    InsertCharacterChars(input, &session, &command);

    EXPECT_TRUE(command.output().consumed());
    EXPECT_FALSE(command.output().has_result());
    EXPECT_TRUE(command.output().has_preedit());
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
    EXPECT_EQ(session.context().composer().GetQueryForConversion(), input);
  }
}

TEST_F(SessionTest, RomajiInput) {
  auto table = std::make_shared<composer::Table>();
  table->AddRule("pa", "ぱ", "");
  table->AddRule("n", "ん", "");
  table->AddRule("na", "な", "");
  // This rule makes the "n" rule ambiguous.

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  session.get_internal_composer_only_for_unittest()->SetTable(table);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("pan", &session, &command);

  EXPECT_EQ(command.output().preedit().segment(0).value(), "ぱn");

  command.Clear();

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("ぱん");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->value = "パン";

  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  session.ConvertToHiragana(&command);
  EXPECT_SINGLE_SEGMENT("ぱん", command);

  command.Clear();
  session.ConvertToHalfASCII(&command);
  EXPECT_SINGLE_SEGMENT("pan", command);
}

TEST_F(SessionTest, KanaInput) {
  auto table = std::make_shared<composer::Table>();
  table->AddRule("す゛", "ず", "");

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  session.get_internal_composer_only_for_unittest()->SetTable(table);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  SetSendKeyCommand("m", &command);
  command.mutable_input()->mutable_key()->set_key_string("も");
  session.SendKey(&command);

  SetSendKeyCommand("r", &command);
  command.mutable_input()->mutable_key()->set_key_string("す");
  session.SendKey(&command);

  SetSendKeyCommand("@", &command);
  command.mutable_input()->mutable_key()->set_key_string("゛");
  session.SendKey(&command);

  SetSendKeyCommand("h", &command);
  command.mutable_input()->mutable_key()->set_key_string("く");
  session.SendKey(&command);

  SetSendKeyCommand("!", &command);
  command.mutable_input()->mutable_key()->set_key_string("!");
  session.SendKey(&command);

  EXPECT_EQ(command.output().preedit().segment(0).value(), "もずく！");

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("もずく!");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->value = "もずく！";

  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.ConvertToHalfASCII(&command);
  EXPECT_SINGLE_SEGMENT("mr@h!", command);
}

TEST_F(SessionTest, ExceededComposition) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  const std::string exceeded_preedit(500, 'a');
  ASSERT_EQ(exceeded_preedit.size(), 500);
  InsertCharacterChars(exceeded_preedit, &session, &command);

  std::string long_a;
  for (int i = 0; i < 500; ++i) {
    long_a += "あ";
  }
  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key(long_a);
  converter::Candidate* candidate = segment->add_candidate();
  candidate->value = long_a;

  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.Convert(&command);
  EXPECT_FALSE(command.output().has_candidate_window());

  // The status should remain the preedit status, although the
  // previous command was convert.  The next command makes sure that
  // the preedit will disappear by canceling the preedit status.
  command.Clear();
  command.mutable_input()->mutable_key()->set_special_key(
      commands::KeyEvent::ESCAPE);
  EXPECT_FALSE(command.output().has_preedit());
}

TEST_F(SessionTest, OutputAllCandidateWords) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  Segments segments;
  SetAiueo(&segments);
  InsertCharacterChars("aiueo", &session, &command);

  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  session.Convert(&command);
  {
    const commands::Output& output = command.output();
    EXPECT_TRUE(output.has_all_candidate_words());

    EXPECT_EQ(output.all_candidate_words().focused_index(), 0);
    EXPECT_EQ(output.all_candidate_words().category(), commands::CONVERSION);
#if defined(__linux__) || defined(__wasm__)
    // Cascading window is not supported on Linux, so the size of
    // candidate words is different from other platform.
    // TODO(komatsu): Modify the client for Linux to explicitly change
    // the preference rather than relying on the exceptional default value.
    // [ "あいうえお", "アイウエオ",
    //   "aiueo" (t13n), "AIUEO" (t13n), "Aieuo" (t13n),
    //   "ａｉｕｅｏ"  (t13n), "ＡＩＵＥＯ" (t13n), "Ａｉｅｕｏ" (t13n),
    //   "ｱｲｳｴｵ" (t13n) ]
    EXPECT_EQ(output.all_candidate_words().candidates_size(), 9);
#else   // __linux__ || __wasm__
    // [ "あいうえお", "アイウエオ", "アイウエオ" (t13n), "あいうえお" (t13n),
    //   "aiueo" (t13n), "AIUEO" (t13n), "Aieuo" (t13n),
    //   "ａｉｕｅｏ"  (t13n), "ＡＩＵＥＯ" (t13n), "Ａｉｅｕｏ" (t13n),
    //   "ｱｲｳｴｵ" (t13n) ]
    EXPECT_EQ(output.all_candidate_words().candidates_size(), 11);
#endif  // __linux__ || __wasm__
  }

  command.Clear();
  session.ConvertNext(&command);
  {
    const commands::Output& output = command.output();

    EXPECT_TRUE(output.has_all_candidate_words());

    EXPECT_EQ(output.all_candidate_words().focused_index(), 1);
    EXPECT_EQ(output.all_candidate_words().category(), commands::CONVERSION);
#if defined(__linux__) || defined(__wasm__)
    // Cascading window is not supported on Linux, so the size of
    // candidate words is different from other platform.
    // TODO(komatsu): Modify the client for Linux to explicitly change
    // the preference rather than relying on the exceptional default value.
    // [ "あいうえお", "アイウエオ", "アイウエオ" (t13n), "あいうえお" (t13n),
    //   "aiueo" (t13n), "AIUEO" (t13n), "Aieuo" (t13n),
    //   "ａｉｕｅｏ"  (t13n), "ＡＩＵＥＯ" (t13n), "Ａｉｅｕｏ" (t13n),
    //   "ｱｲｳｴｵ" (t13n) ]
    EXPECT_EQ(output.all_candidate_words().candidates_size(), 9);
#else   // __linux__ || __wasm__
    // [ "あいうえお", "アイウエオ",
    //   "aiueo" (t13n), "AIUEO" (t13n), "Aieuo" (t13n),
    //   "ａｉｕｅｏ"  (t13n), "ＡＩＵＥＯ" (t13n), "Ａｉｅｕｏ" (t13n),
    //   "ｱｲｳｴｵ" (t13n) ]
    EXPECT_EQ(output.all_candidate_words().candidates_size(), 11);
#endif  // __linux__ || __wasm__
  }
}

TEST_F(SessionTest, UndoForComposition) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  // Enable zero query suggest.
  commands::Request request;
  SetupZeroQuerySuggestionReady(true, &session, &request, converter.get());

  // Undo requires capability DELETE_PRECEDING_TEXT.
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);

  commands::Command command;
  Segments segments;
  Segments empty_segments;

  {  // Undo for CommitFirstSuggestion
    SetAiueo(&segments);
    EXPECT_CALL(*converter, StartPrediction(_, _))
        .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));
    InsertCharacterChars("ai", &session, &command);
    EXPECT_EQ(GetComposition(command), "あい");

    // The successful path must return success from the backend commit.
    EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _))
        .WillOnce(Return(true));
    EXPECT_CALL(*converter, FinishConversion(_, _))
        .WillOnce(SetArgPointee<1>(empty_segments));
    command.Clear();
    session.CommitFirstSuggestion(&command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_RESULT("あいうえお", command);
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);

    command.Clear();
    session.Undo(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_TRUE(command.output().has_deletion_range());
    EXPECT_EQ(command.output().deletion_range().offset(), -5);
    EXPECT_EQ(command.output().deletion_range().length(), 5);
    EXPECT_SINGLE_SEGMENT("あい", command);
    EXPECT_EQ(command.output().candidate_window().size(), 2);
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  }
}

TEST_F(SessionTest, RequestUndo) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);

  // It is OK not to check ImeContext::DIRECT because you cannot
  // assign any key event to Undo command in DIRECT mode.
  // See "session/keymap_interface.h".

  InitSessionToPrecomposition(&session);
  EXPECT_TRUE(TryUndoAndAssertDoNothing(&session))
      << "When the UNDO context is empty and the context state is "
         "ImeContext::PRECOMPOSITION, UNDO command should be "
         "ignored. See b/5553298.";

  InitSessionToPrecomposition(&session);
  SetUndoContext(&session, converter.get());
  EXPECT_TRUE(TryUndoAndAssertSuccess(&session));

  InitSessionToPrecomposition(&session);
  SetUndoContext(&session, converter.get());
  session_peer.context_()->set_state(ImeContext::COMPOSITION);
  EXPECT_TRUE(TryUndoAndAssertSuccess(&session));

  InitSessionToPrecomposition(&session);
  SetUndoContext(&session, converter.get());
  session_peer.context_()->set_state(ImeContext::CONVERSION);
  EXPECT_TRUE(TryUndoAndAssertSuccess(&session));
}

TEST_F(SessionTest, FailedUndoDoesNotRevertLearningOrConsumeUndoContext) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);
  SetUndoContext(&session, converter.get());
  SessionTestPeer peer(session);

  const size_t undo_count = peer.undo_contexts_().size();
  ASSERT_GT(undo_count, 0);
  // The last commit has a result, but the client has not advertised support
  // for deleting committed text.  Undo() must reject it without side effects.
  ASSERT_TRUE(session.context().output().has_result());
  ASSERT_EQ(session.context().client_capability().text_deletion() &
                commands::Capability::DELETE_PRECEDING_TEXT, 0);

  commands::Command committed;
  committed.mutable_output()->mutable_result()->set_key("あめ");
  committed.mutable_output()->mutable_result()->set_value("雨");
  ASSERT_TRUE(peer.SetPendingDirectCommitLearningFromCommittedResult(
      committed, "test_failed_undo"));
  ASSERT_TRUE(peer.pending_direct_commit_learning_().pending);

  EXPECT_CALL(*converter, RevertConversion(_)).Times(0);
  commands::Command command;
  SetSendCommandCommand(commands::SessionCommand::UNDO, &command);
  EXPECT_TRUE(session.SendCommand(&command));
  EXPECT_FALSE(command.output().has_deletion_range());
  EXPECT_EQ(peer.undo_contexts_().size(), undo_count);
  EXPECT_TRUE(peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest, RequestUndoDoesNotRollbackBeforeClientAcknowledgement) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);
  SetUndoContext(&session, converter.get());
  SessionTestPeer peer(session);

  commands::Command committed;
  committed.mutable_output()->mutable_result()->set_key("あめ");
  committed.mutable_output()->mutable_result()->set_value("雨");
  ASSERT_TRUE(peer.SetPendingDirectCommitLearningFromCommittedResult(
      committed, "test_request_undo"));
  ASSERT_TRUE(peer.pending_direct_commit_learning_().pending);

  EXPECT_CALL(*converter, RevertConversion(_)).Times(0);
  commands::Command command;
  EXPECT_TRUE(session.RequestUndo(&command));
  EXPECT_TRUE(command.output().consumed());
  ASSERT_TRUE(command.output().has_callback());
  EXPECT_EQ(command.output().callback().session_command().type(),
            commands::SessionCommand::UNDO);
  EXPECT_TRUE(peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest, UndoForSingleSegment) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  // Undo requires capability DELETE_PRECEDING_TEXT.
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);

  commands::Command command;
  Segments segments;

  {  // Create segments
    InsertCharacterChars("aiueo", &session, &command);
    SetAiueo(&segments);
    // Don't use FillT13Ns(). It makes platform dependent segments.
    // TODO(hsumita): Makes FillT13Ns() independent from platforms.
    converter::Candidate* candidate;
    candidate = segments.mutable_segment(0)->add_candidate();
    candidate->value = "aiueo";
    candidate = segments.mutable_segment(0)->add_candidate();
    candidate->value = "AIUEO";
  }

  {  // Undo after commitment of composition
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    command.Clear();
    session.Convert(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_PREEDIT("あいうえお", command);

    EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
        .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
    command.Clear();
    session.Commit(&command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_RESULT("あいうえお", command);

    command.Clear();
    session.Undo(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_TRUE(command.output().has_deletion_range());
    EXPECT_EQ(command.output().deletion_range().offset(), -5);
    EXPECT_EQ(command.output().deletion_range().length(), 5);
    EXPECT_PREEDIT("あいうえお", command);

    // Undo twice - do nothing and keep the previous status.
    command.Clear();
    session.Undo(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_FALSE(command.output().has_deletion_range());
    EXPECT_PREEDIT("あいうえお", command);
  }

  {  // Undo after commitment of conversion
    command.Clear();
    session.ConvertNext(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_PREEDIT("アイウエオ", command);

    EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
        .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
    command.Clear();
    session.Commit(&command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_RESULT("アイウエオ", command);

    command.Clear();
    session.Undo(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_TRUE(command.output().has_deletion_range());
    EXPECT_EQ(command.output().deletion_range().offset(), -5);
    EXPECT_EQ(command.output().deletion_range().length(), 5);
    EXPECT_PREEDIT("アイウエオ", command);

    // Undo twice - do nothing and keep the previous status.
    command.Clear();
    session.Undo(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_FALSE(command.output().has_deletion_range());
    EXPECT_PREEDIT("アイウエオ", command);
  }

  {  // Undo after commitment of conversion with Ctrl-Backspace.
    command.Clear();
    session.ConvertNext(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_PREEDIT("aiueo", command);

    EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
        .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
    command.Clear();
    session.Commit(&command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_RESULT("aiueo", command);

    command.Clear();
    session.Undo(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_TRUE(command.output().has_deletion_range());
    EXPECT_EQ(command.output().deletion_range().offset(), -5);
    EXPECT_EQ(command.output().deletion_range().length(), 5);
    EXPECT_PREEDIT("aiueo", command);
  }

  {
    // If capability does not support DELETE_PRECEDIGN_TEXT, Undo is not
    // performed.
    EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
        .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
    command.Clear();
    session.Commit(&command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_RESULT("aiueo", command);

    // Reset capability
    capability.Clear();
    session.set_client_capability(capability);

    command.Clear();
    session.Undo(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_FALSE(command.output().has_deletion_range());
    EXPECT_FALSE(command.output().has_preedit());
  }
}

TEST_F(SessionTest, ClearUndoContextByKeyEventIssue5529702) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  // Undo requires capability DELETE_PRECEDING_TEXT.
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);

  SetUndoContext(&session, converter.get());

  commands::Command command;

  // Modifier key event does not clear undo context.
  SendKey("Shift", &session, &command);

  // Ctrl+BS should be consumed as UNDO.
  SetSendKeyCommand("Ctrl Backspace", &command);
  command.mutable_input()->mutable_config()->set_session_keymap(
      config::Config::MSIME);
  session.TestSendKey(&command);
  EXPECT_TRUE(command.output().consumed());

  // Probing a pass-through key must *not* clear undo context.
  TestSendKey("LEFT", &session, &command);
  EXPECT_FALSE(command.output().consumed());
  SetSendKeyCommand("Ctrl Backspace", &command);
  command.mutable_input()->mutable_config()->set_session_keymap(
      config::Config::MSIME);
  session.TestSendKey(&command);
  EXPECT_TRUE(command.output().consumed());

  // The actual pass-through key does clear the context (b/5529702).
  SendKey("LEFT", &session, &command);
  EXPECT_FALSE(command.output().consumed());
  SetSendKeyCommand("Ctrl Backspace", &command);
  command.mutable_input()->mutable_config()->set_session_keymap(
      config::Config::MSIME);
  session.TestSendKey(&command);
  EXPECT_FALSE(command.output().consumed());
}

TEST_F(SessionTest, UndoForMultipleSegments) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  // Undo requires capability DELETE_PRECEDING_TEXT.
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);

  commands::Command command;
  Segments segments;

  {  // Create segments
    InsertCharacterChars("key1key2key3", &session, &command);

    converter::Candidate* candidate;
    Segment* segment;

    segment = segments.add_segment();
    segment->set_key("key1");
    candidate = segment->add_candidate();
    candidate->value = "cand1-1";
    candidate = segment->add_candidate();
    candidate->value = "cand1-2";

    segment = segments.add_segment();
    segment->set_key("key2");
    candidate = segment->add_candidate();
    candidate->value = "cand2-1";
    candidate = segment->add_candidate();
    candidate->value = "cand2-2";

    segment = segments.add_segment();
    segment->set_key("key3");
    candidate = segment->add_candidate();
    candidate->value = "cand3-1";
    candidate = segment->add_candidate();
    candidate->value = "cand3-2";
  }

  {  // Undo for CommitCandidate
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    command.Clear();
    session.Convert(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_PREEDIT("cand1-1cand2-1cand3-1", command);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

    // CommitSegments() sets the first segment SUBMITTED.
    segments.mutable_segment(0)->set_segment_type(Segment::SUBMITTED);
    segments.mutable_segment(1)->set_segment_type(Segment::FREE);
    segments.mutable_segment(2)->set_segment_type(Segment::FREE);
    EXPECT_CALL(*converter, CommitSegments(_, _))
        .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
    command.Clear();
    command.mutable_input()->mutable_command()->set_id(1);
    session.CommitCandidate(&command);
    EXPECT_PREEDIT("cand2-1cand3-1", command);
    EXPECT_RESULT("cand1-2", command);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

    command.Clear();
    session.Undo(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_TRUE(command.output().has_deletion_range());
    EXPECT_EQ(command.output().deletion_range().offset(), -7);
    EXPECT_EQ(command.output().deletion_range().length(), 7);
    EXPECT_PREEDIT("cand1-1cand2-1cand3-1", command);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

    // Move to second segment and do the same thing.
    segments.mutable_segment(0)->set_segment_type(Segment::SUBMITTED);
    segments.mutable_segment(1)->set_segment_type(Segment::SUBMITTED);
    segments.mutable_segment(2)->set_segment_type(Segment::FREE);
    EXPECT_CALL(*converter, CommitSegments(_, _))
        .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
    command.Clear();
    session.SegmentFocusRight(&command);
    command.Clear();
    command.mutable_input()->mutable_command()->set_id(1);
    session.CommitCandidate(&command);
    // "cand2-2" is focused
    EXPECT_PREEDIT("cand3-1", command);
    EXPECT_RESULT("cand1-1cand2-2", command);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

    command.Clear();
    session.Undo(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_TRUE(command.output().has_deletion_range());
    EXPECT_EQ(command.output().deletion_range().offset(), -14);
    EXPECT_EQ(command.output().deletion_range().length(), 14);
    // "cand2-1" is focused
    EXPECT_PREEDIT("cand1-1cand2-1cand3-1", command);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  }
  {  // Undo for CommitSegment
    segments.mutable_segment(0)->set_segment_type(Segment::FREE);
    segments.mutable_segment(1)->set_segment_type(Segment::FREE);
    segments.mutable_segment(2)->set_segment_type(Segment::FREE);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    command.Clear();
    session.Convert(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_PREEDIT("cand1-1cand2-1cand3-1", command);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

    command.Clear();
    session.ConvertNext(&command);
    EXPECT_EQ(GetComposition(command), "cand1-2cand2-1cand3-1");
    command.Clear();
    segments.mutable_segment(0)->set_segment_type(Segment::SUBMITTED);
    segments.mutable_segment(1)->set_segment_type(Segment::FREE);
    segments.mutable_segment(2)->set_segment_type(Segment::FREE);
    EXPECT_CALL(*converter, CommitSegments(_, _))
        .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
    session.CommitSegment(&command);
    EXPECT_PREEDIT("cand2-1cand3-1", command);
    EXPECT_RESULT("cand1-2", command);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

    command.Clear();
    session.Undo(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_TRUE(command.output().has_deletion_range());
    EXPECT_EQ(command.output().deletion_range().offset(), -7);
    EXPECT_EQ(command.output().deletion_range().length(), 7);
    EXPECT_PREEDIT("cand1-2cand2-1cand3-1", command);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

    // Move to third segment and do the same thing.
    command.Clear();
    session.SegmentFocusRight(&command);
    command.Clear();
    session.SegmentFocusRight(&command);
    command.Clear();
    session.ConvertNext(&command);
    EXPECT_PREEDIT("cand1-1cand2-1cand3-2", command);
    command.Clear();
    segments.mutable_segment(0)->set_segment_type(Segment::SUBMITTED);
    segments.mutable_segment(1)->set_segment_type(Segment::FREE);
    segments.mutable_segment(2)->set_segment_type(Segment::FREE);
    EXPECT_CALL(*converter, CommitSegments(_, _))
        .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
    // "cand3-2" is focused, but once CommitSegment() runs, which commits
    // the first segment (Ctrl + N on MS-IME),
    // the last segment goes back to the initial candidate ("cand3-1").
    session.CommitSegment(&command);
    EXPECT_PREEDIT("cand2-1cand3-1", command);
    EXPECT_RESULT("cand1-1", command);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

    command.Clear();
    session.Undo(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_TRUE(command.output().has_deletion_range());
    EXPECT_EQ(command.output().deletion_range().offset(), -7);
    EXPECT_EQ(command.output().deletion_range().length(), 7);
    // "cand3-2" is focused
    EXPECT_PREEDIT("cand1-1cand2-1cand3-2", command);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  }
}

TEST_F(SessionTest, UndoForCommittedBracketPairIssue284235847) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  // Undo requires capability DELETE_PRECEDING_TEXT.
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);

  commands::Command command;
  Segments segments;

  {  // Create segments
    InsertCharacterChars("あかっこ", &session, &command);

    converter::Candidate* candidate;
    Segment* segment;

    segment = segments.add_segment();
    segment->set_key("あ");
    candidate = segment->add_candidate();
    candidate->value = "あ";

    segment = segments.add_segment();
    segment->set_key("かっこ");
    candidate = segment->add_candidate();
    candidate->value = "かっこ";
    candidate = segment->add_candidate();
    candidate->value = "（）";
  }

  {  // Commit 1st and 2nd segment
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    command.Clear();
    session.Convert(&command);
    // -> preedit: "あかっこ", result: empty, state: CONVERSION

    // CommitSegments() sets the first segment SUBMITTED.
    segments.mutable_segment(0)->set_segment_type(Segment::SUBMITTED);
    segments.mutable_segment(1)->set_segment_type(Segment::FREE);
    EXPECT_CALL(*converter, CommitSegments(_, _))
        .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
    command.Clear();
    command.mutable_input()->mutable_command()->set_id(1);
    session.CommitCandidate(&command);
    // -> preedit: "かっこ", result: "あ", state: CONVERSION

    // Move to second segment and do the same thing.
    command.Clear();
    session.SegmentFocusRight(&command);
    command.Clear();
    command.mutable_input()->mutable_command()->set_id(1);
    session.CommitCandidate(&command);
    // -> preedit: empty, result: "（）", state: PRECOMPOSITION
  }

  {  // Undo for 2nd segment (ie. bracket pair)
    command.Clear();
    session.Undo(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_TRUE(command.output().has_deletion_range());
    EXPECT_EQ(command.output().deletion_range().offset(), -1);
    EXPECT_EQ(command.output().deletion_range().length(), 2);
    EXPECT_PREEDIT("かっこ", command);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  }
}

TEST_F(SessionTest, MultipleUndo) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  // Undo requires capability DELETE_PRECEDING_TEXT.
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);

  commands::Command command;
  Segments segments;

  {  // Create segments
    InsertCharacterChars("key1key2key3", &session, &command);

    converter::Candidate* candidate;
    Segment* segment;

    segment = segments.add_segment();
    segment->set_key("key1");
    candidate = segment->add_candidate();
    candidate->value = "cand1-1";
    candidate = segment->add_candidate();
    candidate->value = "cand1-2";

    segment = segments.add_segment();
    segment->set_key("key2");
    candidate = segment->add_candidate();
    candidate->value = "cand2-1";
    candidate = segment->add_candidate();
    candidate->value = "cand2-2";

    segment = segments.add_segment();
    segment->set_key("key3");
    candidate = segment->add_candidate();
    candidate->value = "cand3-1";
    candidate = segment->add_candidate();
    candidate->value = "cand3-2";
  }

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  command.Clear();
  session.Convert(&command);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("cand1-1cand2-1cand3-1", command);
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

  // Commit 1st and 2nd segment
  segments.mutable_segment(0)->set_segment_type(Segment::SUBMITTED);
  segments.mutable_segment(1)->set_segment_type(Segment::FREE);
  segments.mutable_segment(2)->set_segment_type(Segment::FREE);
  EXPECT_CALL(*converter, CommitSegments(_, _))
      .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
  command.Clear();
  command.mutable_input()->mutable_command()->set_id(1);
  session.CommitCandidate(&command);
  EXPECT_PREEDIT("cand2-1cand3-1", command);
  EXPECT_RESULT("cand1-2", command);
  segments.mutable_segment(0)->set_segment_type(Segment::SUBMITTED);
  segments.mutable_segment(1)->set_segment_type(Segment::SUBMITTED);
  segments.mutable_segment(2)->set_segment_type(Segment::FREE);
  EXPECT_CALL(*converter, CommitSegments(_, _))
      .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
  command.Clear();
  command.mutable_input()->mutable_command()->set_id(1);
  session.CommitCandidate(&command);
  EXPECT_PREEDIT("cand3-1", command);
  EXPECT_RESULT("cand2-2", command);
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

  // Undo to revive 2nd commit.
  command.Clear();
  session.Undo(&command);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_TRUE(command.output().has_deletion_range());
  EXPECT_EQ(command.output().deletion_range().offset(), -7);
  EXPECT_EQ(command.output().deletion_range().length(), 7);
  EXPECT_PREEDIT("cand2-1cand3-1", command);
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

  // Try undoing against the 1st commit.
  command.Clear();
  session.Undo(&command);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_TRUE(command.output().has_deletion_range());
  EXPECT_EQ(command.output().deletion_range().offset(), -7);
  EXPECT_EQ(command.output().deletion_range().length(), 7);
  EXPECT_PREEDIT("cand1-1cand2-1cand3-1", command);
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

  // No further undo available.
  command.Clear();
  session.Undo(&command);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_FALSE(command.output().has_deletion_range());
}

TEST_F(SessionTest, UndoOrRewindUndo) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  // Undo requires capability DELETE_PRECEDING_TEXT.
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);

  // Commit twice.
  for (size_t i = 0; i < 2; ++i) {
    commands::Command command;
    Segments segments;
    {  // Create segments
      InsertCharacterChars("aiueo", &session, &command);
      SetAiueo(&segments);
      converter::Candidate* candidate;
      candidate = segments.mutable_segment(0)->add_candidate();
      candidate->value = "aiueo";
      candidate = segments.mutable_segment(0)->add_candidate();
      candidate->value = "AIUEO";
    }
    {
      EXPECT_CALL(*converter, StartConversion(_, _))
          .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
      command.Clear();
      session.Convert(&command);
      EXPECT_FALSE(command.output().has_result());
      EXPECT_PREEDIT("あいうえお", command);

      EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
          .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
      command.Clear();
      session.Commit(&command);
      EXPECT_FALSE(command.output().has_preedit());
      EXPECT_RESULT("あいうえお", command);
    }
  }
  // Try UndoOrRewind twice.
  // Second trial should not consume the event. Echoback is expected.
  commands::Command command;
  command.Clear();
  session.UndoOrRewind(&command);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("あいうえお", command);
  EXPECT_TRUE(command.output().has_deletion_range());
  command.Clear();
  session.UndoOrRewind(&command);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_deletion_range());
  EXPECT_FALSE(command.output().consumed());
}

TEST_F(SessionTest, UndoOrRewindRewind) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session, *mobile_request_);

  {  // Commit something. It's expected that Undo is not triggered later.
    commands::Command command;
    Segments segments;
    InsertCharacterChars("aiueo", &session, &command);
    SetAiueo(&segments);
    converter::Candidate* candidate;
    candidate = segments.mutable_segment(0)->add_candidate();
    candidate->value = "aiueo";
    candidate = segments.mutable_segment(0)->add_candidate();
    candidate->value = "AIUEO";

    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    command.Clear();
    session.Convert(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_PREEDIT("あいうえお", command);

    EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
        .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
    command.Clear();
    session.Commit(&command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_RESULT("あいうえお", command);
  }

  Segments segments;
  {
    Segment* segment;
    segment = segments.add_segment();
    AddCandidate("e", "e", segment);
    AddCandidate("e", "E", segment);
  }
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));

  commands::Command command;
  InsertCharacterChars("11111", &session, &command);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("お", command);
  EXPECT_FALSE(command.output().has_deletion_range());
  EXPECT_TRUE(command.output().has_all_candidate_words());

  command.Clear();
  session.UndoOrRewind(&command);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("え", command);
  EXPECT_FALSE(command.output().has_deletion_range());
  EXPECT_TRUE(command.output().has_all_candidate_words());
}

TEST_F(SessionTest, StopKeyToggling) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session, *mobile_request_);

  Segments segments;
  {
    Segment* segment;
    segment = segments.add_segment();
    AddCandidate("placeholder", "PLACEHOLDER", segment);
  }

  // StartPrediction() is called twice in InsertChararcterChars(),
  // but it is not called in StopKeyToggling().
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .Times(2)
      .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));

  commands::Command command;
  InsertCharacterChars("1", &session, &command);
  EXPECT_PREEDIT("あ", command);
  EXPECT_EQ(command.output().all_candidate_words().candidates_size(), 1);

  command.Clear();
  session.StopKeyToggling(&command);
  EXPECT_EQ(command.output().all_candidate_words().candidates_size(), 1);

  command.Clear();
  InsertCharacterChars("1", &session, &command);
  EXPECT_PREEDIT("ああ", command);
  EXPECT_EQ(command.output().all_candidate_words().candidates_size(), 1);
}

TEST_F(SessionTest, CommitRawText) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  {  // From composition mode.
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;
    InsertCharacterChars("abc", &session, &command);
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);

    Segments segments;
    {  // Initialize segments.
      Segment* segment = segments.add_segment();
      segment->set_key("あｂｃ");
      segment->add_candidate()->value = "あべし";
    }

    command.Clear();
    SetSendCommandCommand(commands::SessionCommand::COMMIT_RAW_TEXT, &command);
    session.SendCommand(&command);
    EXPECT_RESULT_AND_KEY("abc", "abc", command);
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
    Mock::VerifyAndClearExpectations(converter.get());
  }
  {  // From conversion mode.
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;
    InsertCharacterChars("abc", &session, &command);
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);

    Segments segments;
    {  // Initialize segments.
      Segment* segment = segments.add_segment();
      segment->set_key("あｂｃ");
      segment->add_candidate()->value = "あべし";
    }

    const ConversionRequest request = CreateConversionRequest(session);
    FillT13Ns(request, &segments);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    command.Clear();
    session.Convert(&command);
    EXPECT_PREEDIT("あべし", command);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

    command.Clear();
    SetSendCommandCommand(commands::SessionCommand::COMMIT_RAW_TEXT, &command);
    session.SendCommand(&command);
    EXPECT_RESULT_AND_KEY("abc", "abc", command);
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
    Mock::VerifyAndClearExpectations(converter.get());
  }
}

TEST_F(SessionTest, CommitRawTextKanaInput) {
  auto table = std::make_shared<composer::Table>();
  table->AddRule("す゛", "ず", "");

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  session.get_internal_composer_only_for_unittest()->SetTable(table);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  SetSendKeyCommand("m", &command);
  command.mutable_input()->mutable_key()->set_key_string("も");
  session.SendKey(&command);

  SetSendKeyCommand("r", &command);
  command.mutable_input()->mutable_key()->set_key_string("す");
  session.SendKey(&command);

  SetSendKeyCommand("@", &command);
  command.mutable_input()->mutable_key()->set_key_string("゛");
  session.SendKey(&command);

  SetSendKeyCommand("h", &command);
  command.mutable_input()->mutable_key()->set_key_string("く");
  session.SendKey(&command);

  SetSendKeyCommand("!", &command);
  command.mutable_input()->mutable_key()->set_key_string("!");
  session.SendKey(&command);

  EXPECT_EQ(command.output().preedit().segment(0).value(), "もずく！");

  command.Clear();
  SetSendCommandCommand(commands::SessionCommand::COMMIT_RAW_TEXT, &command);
  session.SendCommand(&command);
  EXPECT_RESULT_AND_KEY("mr@h!", "mr@h!", command);
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
}

TEST_F(SessionTest, ConvertNextPagePrevPage) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  commands::Command command;

  InitSessionToPrecomposition(&session);

  // Should be ignored in precomposition state.
  {
    command.Clear();
    command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
    command.mutable_input()->mutable_command()->set_type(
        commands::SessionCommand::CONVERT_NEXT_PAGE);
    ASSERT_TRUE(session.SendCommand(&command));
    EXPECT_TRUE(command.output().consumed());

    command.Clear();
    command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
    command.mutable_input()->mutable_command()->set_type(
        commands::SessionCommand::CONVERT_PREV_PAGE);
    ASSERT_TRUE(session.SendCommand(&command));
    EXPECT_TRUE(command.output().consumed());
  }

  InsertCharacterChars("aiueo", &session, &command);
  EXPECT_PREEDIT("あいうえお", command);

  // Should be ignored in composition state.
  {
    command.Clear();
    command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
    command.mutable_input()->mutable_command()->set_type(
        commands::SessionCommand::CONVERT_NEXT_PAGE);
    ASSERT_TRUE(session.SendCommand(&command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_PREEDIT("あいうえお", command) << "should do nothing";

    command.Clear();
    command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
    command.mutable_input()->mutable_command()->set_type(
        commands::SessionCommand::CONVERT_PREV_PAGE);
    ASSERT_TRUE(session.SendCommand(&command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_PREEDIT("あいうえお", command) << "should do nothing";
  }

  // Generate sequential candidates as follows.
  //   "page0-cand0"
  //   "page0-cand1"
  //   ...
  //   "page0-cand8"
  //   "page1-cand0"
  //   ...
  //   "page1-cand8"
  //   "page2-cand0"
  //   ...
  //   "page2-cand8"
  {
    Segments segments;
    Segment* segment = nullptr;
    segment = segments.add_segment();
    segment->set_key("あいうえお");
    for (int page_index = 0; page_index < 3; ++page_index) {
      for (int cand_index = 0; cand_index < 9; ++cand_index) {
        segment->add_candidate()->value =
            absl::StrFormat("page%d-cand%d", page_index, cand_index);
      }
    }
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  }

  // Make sure the selected candidate changes as follows.
  //                              -> Convert
  //  -> "page0-cand0" -> SendCommand/CONVERT_NEXT_PAGE
  //  -> "page1-cand0" -> SendCommand/CONVERT_PREV_PAGE
  //  -> "page0-cand0" -> SendCommand/CONVERT_PREV_PAGE
  //  -> "page2-cand0"

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  EXPECT_PREEDIT("page0-cand0", command);

  command.Clear();
  command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
  command.mutable_input()->mutable_command()->set_type(
      commands::SessionCommand::CONVERT_NEXT_PAGE);
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_PREEDIT("page1-cand0", command);

  command.Clear();
  command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
  command.mutable_input()->mutable_command()->set_type(
      commands::SessionCommand::CONVERT_PREV_PAGE);
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_PREEDIT("page0-cand0", command);

  command.Clear();
  command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
  command.mutable_input()->mutable_command()->set_type(
      commands::SessionCommand::CONVERT_PREV_PAGE);
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_PREEDIT("page2-cand0", command);
}

TEST_F(SessionTest, NeedlessClearUndoContext) {
  // This is a unittest against http://b/3423910.
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  // Undo requires capability DELETE_PRECEDING_TEXT.
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);
  commands::Command command;

  {  // Conversion -> Send Shift -> Undo
    Segments segments;
    InsertCharacterChars("aiueo", &session, &command);
    const ConversionRequest request = CreateConversionRequest(session);
    SetAiueo(&segments);
    FillT13Ns(request, &segments);

    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));
    command.Clear();
    session.Convert(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_PREEDIT("あいうえお", command);

    EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
        .WillRepeatedly(DoAll(SetArgPointee<0>(segments), Return(true)));
    command.Clear();
    session.Commit(&command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_RESULT("あいうえお", command);

    SendKey("Shift", &session, &command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_FALSE(command.output().has_preedit());

    command.Clear();
    session.Undo(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_TRUE(command.output().has_deletion_range());
    EXPECT_EQ(command.output().deletion_range().offset(), -5);
    EXPECT_EQ(command.output().deletion_range().length(), 5);
    EXPECT_PREEDIT("あいうえお", command);
  }

  {  // Type "aiueo" -> Convert -> Type "a" -> Escape -> Undo
    Segments segments;
    InsertCharacterChars("aiueo", &session, &command);
    const ConversionRequest request = CreateConversionRequest(session);
    SetAiueo(&segments);
    FillT13Ns(request, &segments);

    command.Clear();
    session.Convert(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_PREEDIT("あいうえお", command);

    SendKey("a", &session, &command);
    EXPECT_RESULT("あいうえお", command);
    EXPECT_SINGLE_SEGMENT("あ", command);

    SendKey("Escape", &session, &command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_FALSE(command.output().has_preedit());

    command.Clear();
    session.Undo(&command);

    // Undo did nothing because the undo stack emptied by Escape event,
    // which modified the composition.
    EXPECT_FALSE(command.output().has_result());
    EXPECT_FALSE(command.output().has_deletion_range());
    EXPECT_FALSE(command.output().has_result());
  }
}

TEST_F(SessionTest, ClearUndoContextAfterDirectInputAfterConversion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  // Prepare Numpad
  config::Config config;
  config.set_numpad_character_form(config::Config::NUMPAD_DIRECT_INPUT);
  // Update KeyEventTransformer
  session.SetConfig(config);

  // Undo requires capability DELETE_PRECEDING_TEXT.
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);
  commands::Command command;

  // Cleate segments
  Segments segments;
  InsertCharacterChars("aiueo", &session, &command);
  const ConversionRequest request = CreateConversionRequest(session);
  SetAiueo(&segments);
  FillT13Ns(request, &segments);

  // Convert
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  command.Clear();
  session.Convert(&command);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("あいうえお", command);
  // Direct input
  SendKey("Numpad0", &session, &command);
  EXPECT_TRUE(GetComposition(command).empty());
  EXPECT_RESULT("あいうえお0", command);

  // Undo - Do NOT nothing
  command.Clear();
  session.Undo(&command);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_FALSE(command.output().has_deletion_range());
  EXPECT_FALSE(command.output().has_preedit());
}

TEST_F(SessionTest, TemporaryCompositionModeAfterUndo) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  // This is a unittest against http://b/3423599.
  Session session(engine);
  InitSessionToPrecomposition(&session);

  // Undo requires capability DELETE_PRECEDING_TEXT.
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);
  commands::Command command;

  // Shift + Ascii triggers temporary input mode switch.
  SendKey("A", &session, &command);
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);
  SendKey("Enter", &session, &command);
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);

  // Undo and keep temporary input mode correct
  command.Clear();
  session.Undo(&command);
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("A", command);
  SendKey("Enter", &session, &command);
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);

  // Undo and input additional "A" with temporary input mode.
  command.Clear();
  session.Undo(&command);
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);
  SendKey("A", &session, &command);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("AA", command);
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

  // Input additional "a" with original input mode.
  SendKey("a", &session, &command);
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("AAあ", command);

  // Submit and Undo
  SendKey("Enter", &session, &command);
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
  command.Clear();
  session.Undo(&command);
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("AAあ", command);

  // Input additional "Aa"
  SendKey("A", &session, &command);
  SendKey("a", &session, &command);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("AAあAa", command);
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

  // Submit and Undo
  SendKey("Enter", &session, &command);
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
  command.Clear();
  session.Undo(&command);
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("AAあAa", command);
}

TEST_F(SessionTest, DCHECKFailureAfterUndo) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  // This is a unittest against http://b/3437358.
  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);
  commands::Command command;

  InsertCharacterChars("abe", &session, &command);
  command.Clear();
  session.Commit(&command);
  command.Clear();
  session.Undo(&command);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("あべ", command);

  InsertCharacterChars("s", &session, &command);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("あべs", command);

  InsertCharacterChars("h", &session, &command);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("あべsh", command);

  InsertCharacterChars("i", &session, &command);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("あべし", command);
}

TEST_F(SessionTest, ConvertToFullOrHalfAlphanumericAfterUndo) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  // This is a unittest against http://b/3423592.
  Session session(engine);
  InitSessionToPrecomposition(&session);

  // Undo requires capability DELETE_PRECEDING_TEXT.
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);

  Segments segments;
  SetAiueo(&segments);
  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);

  {  // ConvertToHalfASCII
    commands::Command command;
    InsertCharacterChars("aiueo", &session, &command);

    SendKey("Enter", &session, &command);
    command.Clear();
    session.Undo(&command);
    EXPECT_FALSE(command.output().has_result());
    ASSERT_TRUE(command.output().has_preedit());
    EXPECT_EQ(GetComposition(command), "あいうえお");

    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    command.Clear();
    session.ConvertToHalfASCII(&command);
    EXPECT_FALSE(command.output().has_result());
    ASSERT_TRUE(command.output().has_preedit());
    EXPECT_EQ(GetComposition(command), "aiueo");
    Mock::VerifyAndClearExpectations(converter.get());
  }

  {  // ConvertToFullASCII
    commands::Command command;
    InsertCharacterChars("aiueo", &session, &command);

    SendKey("Enter", &session, &command);
    command.Clear();
    session.Undo(&command);
    EXPECT_FALSE(command.output().has_result());
    ASSERT_TRUE(command.output().has_preedit());
    EXPECT_EQ(GetComposition(command), "あいうえお");

    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    command.Clear();
    session.ConvertToFullASCII(&command);
    EXPECT_FALSE(command.output().has_result());
    ASSERT_TRUE(command.output().has_preedit());
    EXPECT_EQ(GetComposition(command), "ａｉｕｅｏ");
    Mock::VerifyAndClearExpectations(converter.get());
  }
}

TEST_F(SessionTest, ComposeVoicedSoundMarkAfterUndoIssue5369632) {
  // This is a unittest against http://b/5369632.
  config::Config config;
  config.set_preedit_method(config::Config::KANA);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  session.SetConfig(config);
  InitSessionToPrecomposition(&session);

  // Undo requires capability DELETE_PRECEDING_TEXT.
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);

  commands::Command command;

  InsertCharacterCodeAndString('a', "ち", &session, &command);
  EXPECT_EQ(GetComposition(command), "ち");

  SendKey("Enter", &session, &command);
  command.Clear();
  session.Undo(&command);

  EXPECT_FALSE(command.output().has_result());
  ASSERT_TRUE(command.output().has_preedit());
  EXPECT_EQ(GetComposition(command), "ち");

  InsertCharacterCodeAndString('@', "゛", &session, &command);
  EXPECT_FALSE(command.output().has_result());
  ASSERT_TRUE(command.output().has_preedit());
  EXPECT_EQ(GetComposition(command), "ぢ");
}

TEST_F(SessionTest, SpaceOnAlphanumeric) {
  commands::Request request;
  commands::Command command;

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  {
    request.set_space_on_alphanumeric(commands::Request::COMMIT);

    Session session(engine);
    InitSessionToPrecomposition(&session, request);

    SendKey("A", &session, &command);
    EXPECT_EQ(GetComposition(command), "A");

    SendKey("Space", &session, &command);
    EXPECT_RESULT("A ", command);
    Mock::VerifyAndClearExpectations(converter.get());
  }

  {
    request.set_space_on_alphanumeric(
        commands::Request::SPACE_OR_CONVERT_COMMITTING_COMPOSITION);

    Session session(engine);
    InitSessionToPrecomposition(&session, request);

    SendKey("A", &session, &command);
    EXPECT_EQ(GetComposition(command), "A");

    SendKey("Space", &session, &command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_EQ(GetComposition(command), "A ");

    SendKey("a", &session, &command);
    EXPECT_RESULT("A ", command);
    EXPECT_EQ(GetComposition(command), "あ");
    Mock::VerifyAndClearExpectations(converter.get());
  }

  {
    request.set_space_on_alphanumeric(
        commands::Request::SPACE_OR_CONVERT_KEEPING_COMPOSITION);

    Session session(engine);
    InitSessionToPrecomposition(&session, request);

    SendKey("A", &session, &command);
    EXPECT_EQ(GetComposition(command), "A");

    SendKey("Space", &session, &command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_EQ(GetComposition(command), "A ");

    SendKey("a", &session, &command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_EQ(GetComposition(command), "A a");
    Mock::VerifyAndClearExpectations(converter.get());
  }
}

TEST_F(SessionTest, Issue1805239) {
  // This is a unittest against http://b/1805239.
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("watasinonamae", &session, &command);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("わたしの");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->value = "私の";
  candidate = segment->add_candidate();
  candidate->value = "渡しの";
  segment = segments.add_segment();
  segment->set_key("名前");
  candidate = segment->add_candidate();
  candidate->value = "なまえ";
  candidate = segment->add_candidate();
  candidate->value = "ナマエ";

  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  SendSpecialKey(commands::KeyEvent::SPACE, &session, &command);
  SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
  SendSpecialKey(commands::KeyEvent::SPACE, &session, &command);
  EXPECT_TRUE(command.output().has_candidate_window());

  SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
  EXPECT_FALSE(command.output().has_candidate_window());

  SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
  EXPECT_FALSE(command.output().has_candidate_window());

  SendSpecialKey(commands::KeyEvent::SPACE, &session, &command);
  EXPECT_TRUE(command.output().has_candidate_window());

  SendSpecialKey(commands::KeyEvent::SPACE, &session, &command);
  EXPECT_TRUE(command.output().has_candidate_window());

  SendSpecialKey(commands::KeyEvent::SPACE, &session, &command);
  EXPECT_TRUE(command.output().has_candidate_window());

  SendSpecialKey(commands::KeyEvent::SPACE, &session, &command);
  EXPECT_TRUE(command.output().has_candidate_window());
}

TEST_F(SessionTest, Issue1816861) {
  // This is a unittest against http://b/1816861
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("kamabokonoinbou", &session, &command);
  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("かまぼこの");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->value = "かまぼこの";
  candidate = segment->add_candidate();
  candidate->value = "カマボコの";
  segment = segments.add_segment();
  segment->set_key("いんぼう");
  candidate = segment->add_candidate();
  candidate->value = "陰謀";
  candidate = segment->add_candidate();
  candidate->value = "印房";

  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  SendSpecialKey(commands::KeyEvent::SPACE, &session, &command);
  SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
  SendSpecialKey(commands::KeyEvent::SPACE, &session, &command);
  SendSpecialKey(commands::KeyEvent::BACKSPACE, &session, &command);
  SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
  SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
  SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
  SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
  SendSpecialKey(commands::KeyEvent::BACKSPACE, &session, &command);
  SendSpecialKey(commands::KeyEvent::BACKSPACE, &session, &command);
  SendSpecialKey(commands::KeyEvent::BACKSPACE, &session, &command);
  SendSpecialKey(commands::KeyEvent::BACKSPACE, &session, &command);
  SendSpecialKey(commands::KeyEvent::BACKSPACE, &session, &command);

  segments.Clear();
  segment = segments.add_segment();
  segment->set_key("いんぼう");
  candidate = segment->add_candidate();
  candidate->value = "陰謀";
  candidate = segment->add_candidate();
  candidate->value = "陰謀論";
  candidate = segment->add_candidate();
  candidate->value = "陰謀説";

  EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .WillOnce(DoAll(SetArgPointee<2>(segments), Return(true)));

  SendSpecialKey(commands::KeyEvent::TAB, &session, &command);
}

TEST_F(SessionTest, T13NWithResegmentation) {
  // This is a unittest against http://b/3272827
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("kamabokonoinbou", &session, &command);

  {
    Segments segments;
    Segment* segment;
    segment = segments.add_segment();
    segment->set_key("かまぼこの");
    converter::Candidate* candidate = segment->add_candidate();
    candidate->value = "かまぼこの";
    candidate = segment->add_candidate();
    candidate->value = "カマボコの";

    segment = segments.add_segment();
    segment->set_key("いんぼう");
    candidate = segment->add_candidate();
    candidate->value = "陰謀";
    candidate = segment->add_candidate();
    candidate->value = "印房";
    const ConversionRequest request = CreateConversionRequest(session);
    FillT13Ns(request, &segments);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  }
  {
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key("かまぼこの");
    converter::Candidate* candidate = segment->add_candidate();
    candidate->value = "かまぼこの";
    candidate = segment->add_candidate();
    candidate->value = "カマボコの";

    segment = segments.add_segment();
    segment->set_key("いんぼ");
    candidate = segment->add_candidate();
    candidate->value = "いんぼ";
    candidate = segment->add_candidate();
    candidate->value = "インボ";

    segment = segments.add_segment();
    segment->set_key("う");
    candidate = segment->add_candidate();
    candidate->value = "ウ";
    candidate = segment->add_candidate();
    candidate->value = "卯";

    const ConversionRequest request = CreateConversionRequest(session);
    FillT13Ns(request, &segments);
    EXPECT_CALL(*converter, ResizeSegment(_, _, _, _))
        .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
  }

  // Start conversion
  SendSpecialKey(commands::KeyEvent::SPACE, &session, &command);
  // Select second segment
  SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
  // Shrink segment
  SendKey("Shift left", &session, &command);
  // Convert to T13N (Half katakana)
  SendKey("F8", &session, &command);

  EXPECT_EQ(command.output().preedit().segment(1).value(), "ｲﾝﾎﾞ");
}

TEST_F(SessionTest, Shortcut) {
  const config::Config::SelectionShortcut kDataShortcut[] = {
      config::Config::NO_SHORTCUT,
      config::Config::SHORTCUT_123456789,
      config::Config::SHORTCUT_ASDFGHJKL,
  };
  const std::string kDataExpected[][2] = {
      {"", ""},
      {"1", "2"},
      {"a", "s"},
  };
  for (size_t i = 0; i < std::size(kDataShortcut); ++i) {
    config::Config::SelectionShortcut shortcut = kDataShortcut[i];
    const std::string* expected = kDataExpected[i];

    config::Config config;
    config.set_selection_shortcut(shortcut);

    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);

    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);

    Segments segments;
    SetAiueo(&segments);
    const ImeContext& context = session.context();
    const ConversionRequest request =
        ConversionRequestBuilder()
            .SetComposer(context.composer())
            .SetRequestView(context.GetRequest())
            .SetContextView(context.client_context())
            .SetConfigView(context.GetConfig())
            .Build();
    FillT13Ns(request, &segments);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

    commands::Command command;
    InsertCharacterChars("aiueo", &session, &command);

    command.Clear();
    session.Convert(&command);

    command.Clear();
    // Convert next
    SendSpecialKey(commands::KeyEvent::SPACE, &session, &command);
    ASSERT_TRUE(command.output().has_candidate_window());
    const commands::CandidateWindow& candidate_window =
        command.output().candidate_window();
    EXPECT_EQ(candidate_window.candidate(0).annotation().shortcut(),
              expected[0]);
    EXPECT_EQ(candidate_window.candidate(1).annotation().shortcut(),
              expected[1]);
  }
}

TEST_F(SessionTest, ShortcutWithCapsLockIssue5655743) {
  config::Config config;
  config.set_selection_shortcut(config::Config::SHORTCUT_ASDFGHJKL);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  session.SetConfig(config);
  InitSessionToPrecomposition(&session);

  Segments segments;
  SetAiueo(&segments);
  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);

  command.Clear();
  session.Convert(&command);

  command.Clear();
  // Convert next
  SendSpecialKey(commands::KeyEvent::SPACE, &session, &command);
  ASSERT_TRUE(command.output().has_candidate_window());

  const commands::CandidateWindow& candidate_window =
      command.output().candidate_window();
  EXPECT_EQ(candidate_window.candidate(0).annotation().shortcut(), "a");
  EXPECT_EQ(candidate_window.candidate(1).annotation().shortcut(), "s");

  // Select the second candidate by 's' key when the CapsLock is enabled.
  // Note that "CAPS S" means that 's' key is pressed w/o shift key.
  // See the description in command.proto.
  EXPECT_TRUE(SendKey("CAPS S", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(GetComposition(command), "アイウエオ");
}

TEST_F(SessionTest, ShortcutFromVK) {
  config::Config config;
  config.set_selection_shortcut(config::Config::SHORTCUT_123456789);
  Request client_request;
  client_request.set_special_romanji_table(Request::QWERTY_MOBILE_TO_HIRAGANA);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  session.SetConfig(config);
  InitSessionToPrecomposition(&session, client_request);

  Segments segments;
  SetAiueo(&segments);
  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);

  command.Clear();
  session.Convert(&command);

  command.Clear();
  // Convert next
  SendSpecialKey(commands::KeyEvent::SPACE, &session, &command);
  ASSERT_TRUE(command.output().has_candidate_window());

  const commands::CandidateWindow& candidate_window =
      command.output().candidate_window();
  EXPECT_EQ(candidate_window.candidate(0).annotation().shortcut(), "1");
  EXPECT_EQ(candidate_window.candidate(1).annotation().shortcut(), "2");

  // Because the request has a special romaji table (== the event is from VK),
  // "1" must be treated not as shortcut selection but as character insertion.
  EXPECT_TRUE(SendKey("1", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT("アイウエオ", command);
  EXPECT_EQ(GetComposition(command), "1");
}

TEST_F(SessionTest, ExplicitNumpadBindingPrecedesNormalizedKey) {
  MockEngine engine;
  auto converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);
  SetCustomKeymapForSession(
      "Precomposition\tCtrl Numpad0\tInsertFullSpace\n"
      "Precomposition\tCtrl 0\tInsertHalfSpace\n"
      "Composition\tSeparator\tCancel\n"
      "Composition\tEnter\tCommit", &session);
  commands::Command command;
  ASSERT_TRUE(TestSendKey("LeftCtrl Numpad0", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  ASSERT_TRUE(SendKey("LeftCtrl Numpad0", &session, &command));
  EXPECT_RESULT("　", command);
  ASSERT_TRUE(SendKey("Ctrl 0", &session, &command));
  EXPECT_RESULT(" ", command);
  ASSERT_TRUE(SendKey("a", &session, &command));
  ASSERT_TRUE(SendKey("Separator", &session, &command));
  EXPECT_FALSE(command.output().has_result());
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  ASSERT_TRUE(SendKey("a", &session, &command));
  ASSERT_TRUE(SendKey("Enter", &session, &command));
  EXPECT_RESULT("あ", command);
}

TEST_F(SessionTest, NumpadKey) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  config::Config config;
  config.set_numpad_character_form(config::Config::NUMPAD_DIRECT_INPUT);
  session.SetConfig(config);

  // In the Precomposition state, numpad keys should not be consumed.
  EXPECT_TRUE(TestSendKey("Numpad1", &session, &command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_TRUE(SendKey("Numpad1", &session, &command));
  EXPECT_FALSE(command.output().consumed());

  EXPECT_TRUE(TestSendKey("Add", &session, &command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_TRUE(SendKey("Add", &session, &command));
  EXPECT_FALSE(command.output().consumed());

  EXPECT_TRUE(TestSendKey("Equals", &session, &command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_TRUE(SendKey("Equals", &session, &command));
  EXPECT_FALSE(command.output().consumed());

  EXPECT_TRUE(TestSendKey("Separator", &session, &command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_TRUE(SendKey("Separator", &session, &command));
  EXPECT_FALSE(command.output().consumed());

  EXPECT_TRUE(GetComposition(command).empty());

  config.set_numpad_character_form(config::Config::NUMPAD_HALF_WIDTH);
  session.SetConfig(config);

  // In the Precomposition state, numpad keys should not be consumed.
  EXPECT_TRUE(TestSendKey("Numpad1", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_TRUE(SendKey("Numpad1", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(GetComposition(command), "1");

  EXPECT_TRUE(TestSendKey("Add", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_TRUE(SendKey("Add", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(GetComposition(command), "1+");

  EXPECT_TRUE(TestSendKey("Equals", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_TRUE(SendKey("Equals", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(GetComposition(command), "1+=");

  EXPECT_TRUE(TestSendKey("Separator", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_TRUE(SendKey("Separator", &session, &command));
  EXPECT_TRUE(command.output().consumed());

  EXPECT_TRUE(GetComposition(command).empty());

  // "0" follows the digit form, half width by default.
  EXPECT_TRUE(TestSendKey("0", &session, &command));
  EXPECT_TRUE(SendKey("0", &session, &command));

  EXPECT_SINGLE_SEGMENT_AND_KEY("0", "0", command);

  // In the Composition state, DIVIDE on the pre-edit should be treated as "/".
  EXPECT_TRUE(TestSendKey("Divide", &session, &command));
  EXPECT_TRUE(SendKey("Divide", &session, &command));

  EXPECT_SINGLE_SEGMENT_AND_KEY("0/", "0/", command);

  // In the Composition state, "Numpad0" should be treated as half-width "0".
  EXPECT_TRUE(SendKey("Numpad0", &session, &command));

  EXPECT_SINGLE_SEGMENT_AND_KEY("0/0", "0/0", command);

  // Separator should be treated as Enter.
  EXPECT_TRUE(TestSendKey("Separator", &session, &command));
  EXPECT_TRUE(SendKey("Separator", &session, &command));

  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_RESULT("0/0", command);

  // http://b/2097087
  EXPECT_TRUE(SendKey("0", &session, &command));

  EXPECT_SINGLE_SEGMENT_AND_KEY("0", "0", command);

  EXPECT_TRUE(SendKey("Divide", &session, &command));
  EXPECT_SINGLE_SEGMENT_AND_KEY("0/", "0/", command);

  EXPECT_TRUE(SendKey("Divide", &session, &command));
  EXPECT_SINGLE_SEGMENT_AND_KEY("0//", "0//", command);

  EXPECT_TRUE(SendKey("Subtract", &session, &command));
  EXPECT_TRUE(SendKey("Subtract", &session, &command));
  EXPECT_TRUE(SendKey("Decimal", &session, &command));
  EXPECT_TRUE(SendKey("Decimal", &session, &command));
  EXPECT_SINGLE_SEGMENT_AND_KEY("0//--..", "0//--..", command);
}

TEST_F(SessionTest, KanaSymbols) {
  config::Config config;
  config.set_punctuation_method(config::Config::COMMA_PERIOD);
  config.set_symbol_method(config::Config::CORNER_BRACKET_SLASH);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  session.SetConfig(config);
  InitSessionToPrecomposition(&session);

  {
    commands::Command command;
    SetSendKeyCommand("<", &command);
    command.mutable_input()->mutable_key()->set_key_string("、");
    EXPECT_TRUE(session.SendKey(&command));
    EXPECT_EQ(command.input().key().key_code(), static_cast<uint32_t>(','));
    EXPECT_EQ(command.input().key().key_string(), "，");
    EXPECT_EQ(command.output().preedit().segment(0).value(), "，");
  }
  {
    commands::Command command;
    session.EditCancel(&command);
  }
  {
    commands::Command command;
    SetSendKeyCommand("?", &command);
    command.mutable_input()->mutable_key()->set_key_string("・");
    EXPECT_TRUE(session.SendKey(&command));
    EXPECT_EQ(command.input().key().key_code(), static_cast<uint32_t>('/'));
    EXPECT_EQ(command.input().key().key_string(), "／");
    EXPECT_EQ(command.output().preedit().segment(0).value(), "／");
  }
}

TEST_F(SessionTest, InsertCharacterWithShiftKey) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  {  // Basic behavior
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;
    EXPECT_TRUE(SendKey("a", &session, &command));
    EXPECT_TRUE(SendKey("A", &session, &command));  // "あA"
    EXPECT_TRUE(SendKey("a", &session, &command));  // "あAa"
    // Shift reverts the input mode to Hiragana.
    EXPECT_TRUE(SendKey("Shift", &session, &command));
    EXPECT_TRUE(SendKey("a", &session, &command));  // "あAaあ"
    // Shift does nothing because the input mode has already been reverted.
    EXPECT_TRUE(SendKey("Shift", &session, &command));
    EXPECT_TRUE(SendKey("a", &session, &command));  // "あAaああ"
    EXPECT_EQ(GetComposition(command), "あAaああ");
  }

  {  // Revert back to the previous input mode.
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;
    session.CompositionModeFullKatakana(&command);
    EXPECT_EQ(command.output().mode(), commands::FULL_KATAKANA);
    EXPECT_TRUE(SendKey("a", &session, &command));
    EXPECT_TRUE(SendKey("A", &session, &command));  // "アA"
    EXPECT_TRUE(SendKey("a", &session, &command));  // "アAa"
    // Shift reverts the input mode to Hiragana.
    EXPECT_TRUE(SendKey("Shift", &session, &command));
    EXPECT_TRUE(SendKey("a", &session, &command));  // "アAaア"
    // Shift does nothing because the input mode has already been reverted.
    EXPECT_TRUE(SendKey("Shift", &session, &command));
    EXPECT_TRUE(SendKey("a", &session, &command));  // "アAaアア"
    EXPECT_EQ(GetComposition(command), "アAaアア");
  }
}

TEST_F(SessionTest, ExitTemporaryAlphanumModeAfterCommittingSuggestion1) {
  // This is a unittest against http://b/2977131.
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  EXPECT_TRUE(SendKey("N", &session, &command));
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);  // obsolete
  EXPECT_EQ(command.output().status().mode(), commands::HALF_ASCII);
  // Global mode should be kept as HIRAGANA
  EXPECT_EQ(command.output().status().comeback_mode(), commands::HIRAGANA);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("NFL");
  segment->add_candidate()->value = "NFL";
  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  EXPECT_TRUE(session.Convert(&command));
  EXPECT_FALSE(command.output().has_candidate_window());
  EXPECT_FALSE(command.output().candidate_window().has_focused_index());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);  // obsolete
  EXPECT_EQ(command.output().status().mode(), commands::HIRAGANA);
  EXPECT_EQ(command.output().status().comeback_mode(), commands::HIRAGANA);

  EXPECT_TRUE(SendKey("a", &session, &command));
  EXPECT_FALSE(command.output().has_candidate_window());
  EXPECT_RESULT("NFL", command);
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);  // obsolete
  EXPECT_EQ(command.output().status().mode(), commands::HIRAGANA);
  EXPECT_EQ(command.output().status().comeback_mode(), commands::HIRAGANA);
}

TEST_F(SessionTest, ExitTemporaryAlphanumModeAfterCommittingSuggestion2) {
  // This is a unittest against http://b/2977131.
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  EXPECT_TRUE(SendKey("N", &session, &command));
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);  // obsolete
  EXPECT_EQ(command.output().status().mode(), commands::HALF_ASCII);
  // Global mode should be kept as HIRAGANA
  EXPECT_EQ(command.output().status().comeback_mode(), commands::HIRAGANA);

  {
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key("NFL");
    segment->add_candidate()->value = "NFL";
    EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
        .WillOnce(DoAll(SetArgPointee<2>(segments), Return(true)));
  }

  EXPECT_TRUE(session.PredictAndConvert(&command));
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_TRUE(command.output().candidate_window().has_focused_index());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);  // obsolete
  EXPECT_EQ(command.output().status().mode(), commands::HIRAGANA);
  EXPECT_EQ(command.output().status().comeback_mode(), commands::HIRAGANA);

  EXPECT_TRUE(SendKey("a", &session, &command));
  EXPECT_FALSE(command.output().has_candidate_window());
  EXPECT_RESULT("NFL", command);

  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);  // obsolete
  EXPECT_EQ(command.output().status().mode(), commands::HIRAGANA);
  EXPECT_EQ(command.output().status().comeback_mode(), commands::HIRAGANA);
}

TEST_F(SessionTest, ExitTemporaryAlphanumModeAfterCommittingSugesstion3) {
  // This is a unittest against http://b/2977131.
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  EXPECT_TRUE(SendKey("N", &session, &command));
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);  // obsolete
  EXPECT_EQ(command.output().status().mode(), commands::HALF_ASCII);
  // Global mode should be kept as HIRAGANA
  EXPECT_EQ(command.output().status().comeback_mode(), commands::HIRAGANA);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("NFL");
  segment->add_candidate()->value = "NFL";
  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  EXPECT_TRUE(session.ConvertToHalfASCII(&command));
  EXPECT_FALSE(command.output().has_candidate_window());
  EXPECT_FALSE(command.output().candidate_window().has_focused_index());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);  // obsolete
  EXPECT_EQ(command.output().status().mode(), commands::HIRAGANA);
  EXPECT_EQ(command.output().status().comeback_mode(), commands::HIRAGANA);

  EXPECT_TRUE(SendKey("a", &session, &command));
  EXPECT_FALSE(command.output().has_candidate_window());
  EXPECT_RESULT("NFL", command);
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);  // obsolete
  EXPECT_EQ(command.output().status().mode(), commands::HIRAGANA);
  EXPECT_EQ(command.output().status().comeback_mode(), commands::HIRAGANA);
}

TEST_F(SessionTest, StatusOutput) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  {  // Basic behavior
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;
    EXPECT_TRUE(SendKey("a", &session, &command));  // "あ"
    ASSERT_TRUE(command.output().has_status());
    EXPECT_TRUE(command.output().status().activated());
    // command.output().mode() is going to be obsolete.
    EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
    EXPECT_EQ(command.output().status().mode(), commands::HIRAGANA);
    EXPECT_EQ(command.output().status().comeback_mode(), commands::HIRAGANA);

    EXPECT_TRUE(SendKey("A", &session, &command));  // "あA"
    ASSERT_TRUE(command.output().has_status());
    EXPECT_TRUE(command.output().status().activated());
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);  // obsolete
    EXPECT_EQ(command.output().status().mode(), commands::HALF_ASCII);
    // Global mode should be kept as HIRAGANA
    EXPECT_EQ(command.output().status().comeback_mode(), commands::HIRAGANA);

    EXPECT_TRUE(SendKey("a", &session, &command));  // "あAa"
    ASSERT_TRUE(command.output().has_status());
    EXPECT_TRUE(command.output().status().activated());
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);  // obsolete
    EXPECT_EQ(command.output().status().mode(), commands::HALF_ASCII);
    // Global mode should be kept as HIRAGANA
    EXPECT_EQ(command.output().status().comeback_mode(), commands::HIRAGANA);

    // Shift reverts the input mode to Hiragana.
    EXPECT_TRUE(SendKey("Shift", &session, &command));
    EXPECT_TRUE(SendKey("a", &session, &command));  // "あAaあ"
    ASSERT_TRUE(command.output().has_status());
    EXPECT_TRUE(command.output().status().activated());
    EXPECT_EQ(command.output().mode(), commands::HIRAGANA);  // obsolete
    EXPECT_EQ(command.output().status().mode(), commands::HIRAGANA);
    EXPECT_EQ(command.output().status().comeback_mode(), commands::HIRAGANA);

    EXPECT_TRUE(SendKey("A", &session, &command));  // "あAaあA"
    ASSERT_TRUE(command.output().has_status());
    EXPECT_TRUE(command.output().status().activated());
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);  // obsolete
    EXPECT_EQ(command.output().status().mode(), commands::HALF_ASCII);
    // Global mode should be kept as HIRAGANA
    EXPECT_EQ(command.output().status().comeback_mode(), commands::HIRAGANA);

    // When the IME is deactivated, the temporary composition mode is reset.
    EXPECT_TRUE(SendKey("OFF", &session, &command));  // "あAaあA"
    ASSERT_TRUE(command.output().has_status());
    EXPECT_FALSE(command.output().status().activated());
    // command.output().mode() always returns DIRECT when IME is
    // deactivated.  This is the reason why command.output().mode() is
    // going to be obsolete.
    EXPECT_EQ(command.output().mode(), commands::DIRECT);
    EXPECT_EQ(command.output().status().mode(), commands::HIRAGANA);
    EXPECT_EQ(command.output().status().comeback_mode(), commands::HIRAGANA);
  }

  {  // Katakana mode + Shift key
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;
    session.CompositionModeFullKatakana(&command);
    EXPECT_EQ(command.output().mode(), commands::FULL_KATAKANA);  // obsolete
    EXPECT_EQ(command.output().status().mode(), commands::FULL_KATAKANA);
    EXPECT_EQ(command.output().status().comeback_mode(),
              commands::FULL_KATAKANA);

    EXPECT_TRUE(SendKey("a", &session, &command));
    ASSERT_TRUE(command.output().has_status());
    EXPECT_TRUE(command.output().status().activated());
    EXPECT_EQ(command.output().mode(), commands::FULL_KATAKANA);  // obsolete
    EXPECT_EQ(command.output().status().mode(), commands::FULL_KATAKANA);
    EXPECT_EQ(command.output().status().comeback_mode(),
              commands::FULL_KATAKANA);

    EXPECT_TRUE(SendKey("A", &session, &command));  // "アA"
    ASSERT_TRUE(command.output().has_status());
    EXPECT_TRUE(command.output().status().activated());
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);  // obsolete
    EXPECT_EQ(command.output().status().mode(), commands::HALF_ASCII);
    // Global mode should be kept as FULL_KATAKANA
    EXPECT_EQ(command.output().status().comeback_mode(),
              commands::FULL_KATAKANA);

    // When the IME is deactivated, the temporary composition mode is reset.
    EXPECT_TRUE(SendKey("OFF", &session, &command));  // "アA"
    ASSERT_TRUE(command.output().has_status());
    EXPECT_FALSE(command.output().status().activated());
    // command.output().mode() always returns DIRECT when IME is
    // deactivated.  This is the reason why command.output().mode() is
    // going to be obsolete.
    EXPECT_EQ(command.output().mode(), commands::DIRECT);
    EXPECT_EQ(command.output().status().mode(), commands::FULL_KATAKANA);
    EXPECT_EQ(command.output().status().comeback_mode(),
              commands::FULL_KATAKANA);
  }
}

TEST_F(SessionTest, Suggest) {
  Segments segments_m;
  {
    Segment* segment;
    segment = segments_m.add_segment();
    segment->set_key("M");
    segment->add_candidate()->value = "MOCHA";
    segment->add_candidate()->value = "MOZUKU";
  }

  Segments segments_mo;
  {
    Segment* segment;
    segment = segments_mo.add_segment();
    segment->set_key("MO");
    segment->add_candidate()->value = "MOCHA";
    segment->add_candidate()->value = "MOZUKU";
  }

  Segments segments_moz;
  {
    Segment* segment;
    segment = segments_moz.add_segment();
    segment->set_key("MOZ");
    segment->add_candidate()->value = "MOZUKU";
  }

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  SendKey("M", &session, &command);

  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments_mo), Return(true)));
  SendKey("O", &session, &command);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "MOCHA");

  // moz|
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments_moz), Return(true)));
  SendKey("Z", &session, &command);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate_size(), 1);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "MOZUKU");

  // mo|
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments_mo), Return(true)));
  SendKey("Backspace", &session, &command);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "MOCHA");

  // m|o
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments_mo), Return(true)));
  command.Clear();
  EXPECT_TRUE(session.MoveCursorLeft(&command));
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "MOCHA");

  // mo|
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments_mo), Return(true)));
  command.Clear();
  EXPECT_TRUE(session.MoveCursorToEnd(&command));
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "MOCHA");

  // |mo
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments_mo), Return(true)));
  command.Clear();
  EXPECT_TRUE(session.MoveCursorToBeginning(&command));
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "MOCHA");

  // m|o
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments_mo), Return(true)));
  command.Clear();
  EXPECT_TRUE(session.MoveCursorRight(&command));
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "MOCHA");

  // m|
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments_m), Return(true)));
  command.Clear();
  EXPECT_TRUE(session.Delete(&command));
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "MOCHA");

  Segments segments_m_conv;
  {
    Segment* segment;
    segment = segments_m_conv.add_segment();
    segment->set_key("M");
    segment->add_candidate()->value = "M";
    segment->add_candidate()->value = "m";
  }
  const ConversionRequest request_m_conv = CreateConversionRequest(session);
  FillT13Ns(request_m_conv, &segments_m_conv);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments_m_conv), Return(true)));
  command.Clear();
  EXPECT_TRUE(session.Convert(&command));

  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments_m), Return(true)));
  command.Clear();
  EXPECT_TRUE(session.ConvertCancel(&command));
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "MOCHA");
}

TEST_F(SessionTest, RomajiCorrectionsUseContextAndKeepLiteralFirst) {
  auto engine = EngineFactory::Create().value();
  config::Config config;
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(false);
  commands::Command command;
  struct Example {
    const char* raw;
    const char* correction;
  };
  for (const Example example : {
           Example{"kudasia", "ください"},
           Example{"okuttekudasia", "送ってください"},
           Example{"kpmando", "コマンド"},
           Example{"arigatpu", "ありがとう"},
           Example{"ohayougozaiamsu", "おはようございます"},
           Example{"sukerkou", "助六"},
           Example{"sakananotmaago", "魚の卵"},
           Example{"knseiti-mu", "混成チーム"},
           Example{"brokkuongaku", "バロック音楽"},
           Example{"brokkubei", "ブロック塀"},
       }) {
    SCOPED_TRACE(example.raw);
    Session session(*engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    InsertCharacterChars(example.raw, &session, &command);
    ASSERT_TRUE(SendKey("Space", &session, &command));
    const auto& words = command.output().all_candidate_words();
    ASSERT_GT(words.candidates_size(), 1);
    EXPECT_NE(GetComposition(command), example.correction);
    EXPECT_EQ(words.candidates(1).value(), example.correction);
    EXPECT_TRUE(words.candidates(1).annotation().description().starts_with(
        "<打ち間違え"));
  }
  Session session(*engine);
  session.SetConfig(config);
  InitSessionToPrecomposition(&session);
  InsertCharacterChars("butanokakuni", &session, &command);
  ASSERT_TRUE(SendKey("Space", &session, &command));
  EXPECT_EQ(GetComposition(command), "豚の角煮");
}

TEST_F(SessionTest, ExplicitlyAcceptsInferredCorrectionAndRespectsPrivacy) {
  auto engine = EngineFactory::Create().value();
  config::Config config;
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(false);
  commands::Command command;
  const auto start = [&](Session& session) {
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    InsertCharacterChars("kudasia", &session, &command);
    ASSERT_TRUE(SendKey("Space", &session, &command));
  };
  const auto is_offered_correction = [&](size_t index) {
    const auto& words = command.output().all_candidate_words();
    return words.candidates_size() > index &&
           words.candidates(index).value() == "ください" &&
           words.candidates(index).annotation().description().starts_with(
               "<打ち間違え");
  };
  const auto choose_second = [&](Session& session) {
    ASSERT_TRUE(SendKey("Down", &session, &command));
    ASSERT_TRUE(SendKey("Enter", &session, &command));
    ASSERT_EQ(command.output().result().value(), "ください");
  };
  {
    Session session(*engine);
    start(session);
    ASSERT_TRUE(is_offered_correction(1));
    choose_second(session);
  }
  // Repeated conversion keys land on the second candidate. One choice there
  // must not replace the literal input yet.
  {
    Session session(*engine);
    start(session);
    EXPECT_NE(GetComposition(command), "ください");
    ASSERT_TRUE(is_offered_correction(1));
    choose_second(session);
  }
  // Choosing it again on a later conversion confirms the mapping.
  {
    Session session(*engine);
    start(session);
    EXPECT_EQ(GetComposition(command), "ください");
    // Deleting the confirmed correction from history ...
    ASSERT_TRUE(SendKey("Ctrl Delete", &session, &command));
    EXPECT_TRUE(command.output().consumed());
  }
  // ... must not let inference offer it again from the remaining history.
  {
    Session session(*engine);
    start(session);
    EXPECT_NE(GetComposition(command), "ください");
    for (size_t i = 0;
         i < command.output().all_candidate_words().candidates_size(); ++i) {
      EXPECT_FALSE(is_offered_correction(i)) << i;
    }
  }
  for (bool incognito : {false, true}) {
    config.set_incognito_mode(incognito);
    config.set_learn_typing_corrections(incognito);
    Session session(*engine);
    start(session);
    EXPECT_NE(GetComposition(command), "ください");
    for (const auto& word :
         command.output().all_candidate_words().candidates()) {
      EXPECT_FALSE(word.annotation().description().starts_with("<打ち間違え"));
    }
  }
}

// Typing correction fixes the reading. It works, and learns, whether or not
// suggestions are shown, and suggestions follow the fixed reading.
TEST_F(SessionTest, TypingCorrectionDoesNotDependOnSuggestions) {
  auto engine = EngineFactory::Create().value();
  for (bool suggest : {false, true}) {
    SCOPED_TRACE(suggest);
    ASSERT_TRUE(engine->ClearUserHistory());
    ASSERT_TRUE(engine->ClearUserPrediction());
    config::Config config;
    config.set_use_live_conversion(false);
    config.set_use_zenz_live_correction(false);
    config.set_use_history_suggest(suggest);
    config.set_use_dictionary_suggest(suggest);
    config.set_use_realtime_conversion(suggest);
    commands::Command command;
    const auto type = [&](Session& session) {
      session.SetConfig(config);
      InitSessionToPrecomposition(&session);
      InsertCharacterChars("kudasia", &session, &command);
    };
    const auto pick = [&] {
      Session session(*engine);
      type(session);
      ASSERT_TRUE(SendKey("Space", &session, &command));
      const auto& words = command.output().all_candidate_words();
      ASSERT_GT(words.candidates_size(), 1);
      ASSERT_EQ(words.candidates(1).value(), "ください");
      ASSERT_TRUE(SendKey("Down", &session, &command));
      ASSERT_TRUE(SendKey("Enter", &session, &command));
      ASSERT_EQ(command.output().result().value(), "ください");
    };
    pick();
    pick();
    Session session(*engine);
    type(session);
    if (suggest) {
      const auto& window = command.output().candidate_window();
      ASSERT_GT(window.candidate_size(), 0);
      EXPECT_TRUE(window.candidate(0).value().starts_with("ください"))
          << window.candidate(0).value();
    } else {
      EXPECT_FALSE(command.output().has_candidate_window());
    }
    ASSERT_TRUE(SendKey("Space", &session, &command));
    EXPECT_EQ(GetComposition(command), "ください");
  }
}

// While typing with live conversion, a guessed correction is offered as the
// second suggestion. Picking it there counts like picking it after Space.
TEST_F(SessionTest, GuessedTypingCorrectionIsOfferedAsSecondSuggestion) {
  auto engine = EngineFactory::Create().value();
  ASSERT_TRUE(engine->ClearUserHistory());
  ASSERT_TRUE(engine->ClearUserPrediction());
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_use_zenz_live_correction(false);
  config.set_use_history_suggest(true);
  config.set_use_dictionary_suggest(true);
  config.set_session_keymap(config::Config::MSIME);
  commands::Command command;
  const auto type = [&](Session& session) {
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    InsertCharacterChars("kudasia", &session, &command);
  };
  const auto offered = [&]() -> std::optional<int> {
    const auto& window = command.output().candidate_window();
    for (int i = 0; i < window.candidate_size(); ++i) {
      if (window.candidate(i).value() != "ください") continue;
      EXPECT_EQ(i, 1);
      EXPECT_EQ(window.candidate(i).annotation().description(),
                "<打ち間違え: ください>");
      return window.candidate(i).id();
    }
    return std::nullopt;
  };
  for (int pick = 0; pick < 2; ++pick) {
    SCOPED_TRACE(pick);
    Session session(*engine);
    type(session);
    EXPECT_EQ(GetComposition(command), "下しあ");
    const auto id = offered();
    ASSERT_TRUE(id.has_value());
    command.Clear();
    SetSendCommandCommand(commands::SessionCommand::SUBMIT_CANDIDATE, &command);
    command.mutable_input()->mutable_command()->set_id(*id);
    ASSERT_TRUE(session.SendCommand(&command));
    EXPECT_RESULT("ください", command);
  }
  // Two picks make the correction the live conversion itself.
  Session session(*engine);
  type(session);
  EXPECT_EQ(GetComposition(command), "ください");
}

TEST_F(SessionTest, DeletingSuggestedCorrectionHidesOnlyTheCorrection) {
  auto engine = EngineFactory::Create().value();
  ASSERT_TRUE(engine->ClearUserHistory());
  ASSERT_TRUE(engine->ClearUserPrediction());
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_use_zenz_live_correction(false);
  config.set_use_history_suggest(true);
  config.set_use_dictionary_suggest(true);
  config.set_session_keymap(config::Config::MSIME);
  commands::Command command;
  {
    Session session(*engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    InsertCharacterChars("kudasia", &session, &command);
    const auto& window = command.output().candidate_window();
    ASSERT_GT(window.candidate_size(), 1);
    ASSERT_EQ(window.candidate(1).value(), "ください");
    // Tab goes into the predictions (↓ opens the conversion candidates while
    // typing with live conversion); ↓ moves to ください there.
    ASSERT_TRUE(SendKey("Tab", &session, &command));
    for (int i = 0; i < 10 && GetComposition(command) != "ください"; ++i) {
      ASSERT_TRUE(SendKey("Down", &session, &command));
    }
    ASSERT_EQ(GetComposition(command), "ください");
    ASSERT_TRUE(SendKey("Ctrl Delete", &session, &command));
  }
  Session session(*engine);
  session.SetConfig(config);
  InitSessionToPrecomposition(&session);
  InsertCharacterChars("kudasia", &session, &command);
  for (const auto& candidate :
       command.output().candidate_window().candidate()) {
    EXPECT_NE(candidate.value(), "ください");
  }
  ASSERT_TRUE(SendKey("Space", &session, &command));
  for (const auto& candidate :
       command.output().all_candidate_words().candidates()) {
    EXPECT_NE(candidate.value(), "ください");
  }
  // The word itself is still converted from its own reading.
  Session other(*engine);
  other.SetConfig(config);
  InitSessionToPrecomposition(&other);
  InsertCharacterChars("kudasai", &other, &command);
  EXPECT_EQ(GetComposition(command), "ください");
}

TEST_F(SessionTest, AmbiguousRomajiOmissionUsesPreviousPhrase) {
  auto engine = EngineFactory::Create().value();
  config::Config config;
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(false);
  Session session(*engine);
  session.SetConfig(config);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  const auto convert = [&](const std::string& keys) {
    InsertCharacterChars(keys, &session, &command);
    ASSERT_TRUE(SendKey("Space", &session, &command));
  };
  // The correction covers the leading segments through the edit; the rest
  // of the phrase keeps its own candidates.
  const auto has_confirmation = [&] {
    for (const auto& word :
         command.output().all_candidate_words().candidates()) {
      if (word.value().starts_with("確認") &&
          word.annotation().description().starts_with("<打ち間違え: かくにん"))
        return true;
    }
    return false;
  };
  convert("kakuniwoonegai");
  EXPECT_EQ(GetComposition(command), "角煮をお願い");
  EXPECT_FALSE(has_confirmation());
  ASSERT_TRUE(SendKey("Escape", &session, &command));
  ASSERT_TRUE(SendKey("Escape", &session, &command));
  convert("kakuninwoonegai");
  ASSERT_TRUE(SendKey("Enter", &session, &command));
  ASSERT_EQ(command.output().result().value(), "確認をお願い");
  convert("kakuniwoonegai");
  EXPECT_EQ(GetComposition(command), "角煮をお願い");
  EXPECT_TRUE(has_confirmation());
}

TEST_F(SessionTest, RemembersInlineEditAfterTypingMoreKana) {
  auto engine = EngineFactory::Create().value();
  config::Config config;
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(false);
  commands::Command command;
  for (int observation = 0; observation < 2; ++observation) {
    Session session(*engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    InsertCharacterChars("kudasia", &session, &command);
    ASSERT_TRUE(SendKey("Backspace", &session, &command));
    ASSERT_TRUE(SendKey("Backspace", &session, &command));
    InsertCharacterChars("saine", &session, &command);
    ASSERT_TRUE(SendKey("Space", &session, &command));
    ASSERT_TRUE(SendKey("Enter", &session, &command));
    ASSERT_EQ(command.output().result().value(), "くださいね");
  }
  {
    Session session(*engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    InsertCharacterChars("kudasia", &session, &command);
    ASSERT_TRUE(SendKey("Space", &session, &command));
    EXPECT_NE(GetComposition(command), "ください");
    ASSERT_TRUE(SendKey("Down", &session, &command));
    ASSERT_TRUE(SendKey("Enter", &session, &command));
    ASSERT_EQ(command.output().result().value(), "ください");
  }
  for (const auto& [raw, expected] :
       std::vector<std::pair<std::string, std::string>>{
           {"kudasia", "ください"},
           {"okuttekudasia", "送ってください"},
           {"okuttekudasiane", "送ってくださいね"}}) {
    SCOPED_TRACE(raw);
    Session session(*engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    InsertCharacterChars(raw, &session, &command);
    ASSERT_TRUE(SendKey("Space", &session, &command));
    EXPECT_EQ(GetComposition(command), expected);
    ASSERT_TRUE(SendKey("Enter", &session, &command));
    EXPECT_EQ(command.output().result().value(), expected);
  }
}

class TypingCorrectionRegressionTest : public SessionTest {
 protected:
  void SetUp() override {
    SessionTest::SetUp();
    engine_ = EngineFactory::Create().value();
    engine_->GetModulesForTesting().GetUserHistoryStorage().Wait();
  }

  void TearDown() override {
    engine_.reset();
    SessionTest::TearDown();
  }

  void Start(Session& session, absl::string_view raw) {
    session.SetConfig(config_);
    InitSessionToPrecomposition(&session);
    InsertCharacterChars(raw, &session, &command_);
  }

  void CommitEditTwice(absl::string_view before, int backspaces,
                       absl::string_view replacement, absl::string_view value) {
    for (int i = 0; i < 2; ++i) {
      Session session(*engine_);
      Start(session, before);
      for (int j = 0; j < backspaces; ++j) {
        ASSERT_TRUE(SendKey("Backspace", &session, &command_));
      }
      InsertCharacterChars(replacement, &session, &command_);
      ASSERT_TRUE(SendKey("Space", &session, &command_));
      ASSERT_TRUE(SendKey("Enter", &session, &command_));
      ASSERT_EQ(command_.output().result().value(), value);
    }
  }

  void ChooseCorrection(absl::string_view raw, absl::string_view value) {
    Session session(*engine_);
    Start(session, raw);
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    ASSERT_NE(GetComposition(command_), value);
    const int id = CandidateId(value);
    ASSERT_GE(id, 0);
    SetSendCommandCommand(commands::SessionCommand::SELECT_CANDIDATE,
                          &command_);
    command_.mutable_input()->mutable_command()->set_id(id);
    ASSERT_TRUE(session.SendCommand(&command_));
    ASSERT_TRUE(SendKey("Enter", &session, &command_));
    ASSERT_EQ(command_.output().result().value(), value);
  }

  int CandidateId(absl::string_view value) const {
    for (const auto& word :
         command_.output().all_candidate_words().candidates()) {
      if (word.value() == value) return word.id();
    }
    return -1;
  }

  std::unique_ptr<Engine> engine_;
  config::Config config_;
  commands::Command command_;
};

TEST_F(TypingCorrectionRegressionTest, RewritingAnInflectionKeepsOriginalWord) {
  for (const auto& [raw, replacement, edited, original] :
       {std::tuple{"atarasii", "ku", "新しく", "新しい"},
        std::tuple{"tanoshii", "ku", "楽しく", "楽しい"},
        std::tuple{"aruku", "ke", "歩け", "歩く"}}) {
    SCOPED_TRACE(raw);
    CommitEditTwice(raw, 1, replacement, edited);
    Session session(*engine_);
    Start(session, raw);
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    EXPECT_EQ(GetComposition(command_), original);
  }
}

TEST_F(TypingCorrectionRegressionTest, ThirdCandidateLearnsItsOwnReading) {
  Session session(*engine_);
  Start(session, "askomu");
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  const auto& words = command_.output().all_candidate_words();
  ASSERT_GE(words.candidates_size(), 3);
  EXPECT_EQ(words.candidates(1).value(), "アコム");
  EXPECT_EQ(words.candidates(2).value(), "アスコム");
  EXPECT_EQ(words.candidates(2).annotation().description(),
            "<打ち間違え: あすこむ>");
  // The first choice is offered second again; a later choice confirms it.
  ASSERT_NO_FATAL_FAILURE(ChooseCorrection("askomu", "アスコム"));
  ASSERT_NO_FATAL_FAILURE(ChooseCorrection("askomu", "アスコム"));
  Session next(*engine_);
  Start(next, "askomu");
  ASSERT_TRUE(SendKey("Space", &next, &command_));
  EXPECT_EQ(GetComposition(command_), "アスコム");
  EXPECT_EQ(command_.output()
                .all_candidate_words()
                .candidates(0)
                .annotation()
                .description(),
            "<打ち間違え: あすこむ>");
}

TEST_F(TypingCorrectionRegressionTest, MixedLetterNamesKeepOrdinaryChoices) {
  for (const auto& [raw, correction] :
       {std::pair{"bgata", "方"}, std::pair{"webkaigi", "ウェブ会議"},
        std::pair{"kurasuwdesu", "クラスです"}}) {
    SCOPED_TRACE(raw);
    config_.set_learn_typing_corrections(false);
    Session literal(*engine_);
    Start(literal, raw);
    ASSERT_TRUE(SendKey("Space", &literal, &command_));
    const std::string first = GetComposition(command_);
    ASSERT_TRUE(SendKey("Down", &literal, &command_));
    const std::string next_literal = GetComposition(command_);

    config_.set_learn_typing_corrections(true);
    Session session(*engine_);
    Start(session, raw);
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    EXPECT_EQ(GetComposition(command_), first);
    ASSERT_TRUE(SendKey("Down", &session, &command_));
    EXPECT_EQ(GetComposition(command_), correction);
    ASSERT_TRUE(SendKey("Down", &session, &command_));
    EXPECT_EQ(GetComposition(command_), next_literal);
  }
}

TEST_F(TypingCorrectionRegressionTest, IgnoresPreviouslyLearnedInflectionStem) {
  auto& history = engine_->GetModulesForTesting().GetUserHistoryStorage();
  history.Wait();
  prediction::UserHistoryStorage::Entry entry;
  entry.set_key("あたらしく");
  entry.set_value("新しく");
  entry.set_suggestion_freq(2);
  history.Insert(entry);
  for (int id : {1, 2}) {
    ASSERT_TRUE(history.RecordTypingCorrection("あたらしい", entry.key(),
                                               entry.value(), id,
                                               std::string("く").size()));
  }
  Session session(*engine_);
  Start(session, "atarasii");
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  EXPECT_EQ(GetComposition(command_), "新しい");
  EXPECT_EQ(CandidateId("新し"), -1);
}

TEST_F(TypingCorrectionRegressionTest, LearnedNounAllowsUnrelatedRomajiRepair) {
  CommitEditTwice("kakuni", 1, "nin", "確認");
  ChooseCorrection("kakuni", "確認");
  for (const auto& [raw, guess] :
       {std::pair{"butanokakuniwokudasia", "豚の角煮をください"},
        std::pair{"kakuniwokudasia", "角煮をください"}}) {
    Session session(*engine_);
    Start(session, raw);
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    EXPECT_NE(CandidateId(guess), -1);
    EXPECT_NE(GetComposition(command_), guess);
    if (absl::string_view(raw) == "kakuniwokudasia")
      EXPECT_NE(CandidateId("確認を"), -1);
  }
}

TEST_F(TypingCorrectionRegressionTest, LearnsOtherSegmentsOfCorrectedPhrase) {
  CommitEditTwice("kudasia", 2, "sai", "ください");
  ChooseCorrection("kudasia", "ください");
  for (int i = 0; i < 2; ++i) {
    Session session(*engine_);
    Start(session, "siryouwookuttekudasia");
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    const int id = CandidateId("史料を");
    ASSERT_GE(id, 0);
    SetSendCommandCommand(commands::SessionCommand::SELECT_CANDIDATE,
                          &command_);
    command_.mutable_input()->mutable_command()->set_id(id);
    ASSERT_TRUE(session.SendCommand(&command_));
    ASSERT_TRUE(SendKey("Enter", &session, &command_));
    ASSERT_EQ(command_.output().result().value(), "史料を送ってください");
  }
  Session session(*engine_);
  Start(session, "siri");
  EXPECT_NE(CandidateId("史料"), -1);
  const auto& history = engine_->GetModulesForTesting().GetUserHistoryStorage();
  EXPECT_FALSE(
      history.Lookup("しりょうをおくってくだしあ", "史料を送ってください"));
  EXPECT_FALSE(history.Lookup("くだしあ", "ください"));
}

TEST_F(TypingCorrectionRegressionTest, LearnsPrefixOfCommittedKanjiCompound) {
  CommitEditTwice("nihom", 1, "ngo", "日本語");
  ChooseCorrection("nihom", "日本");
  for (const auto& [raw, expected] :
       {std::pair{"nihom", "日本"}, std::pair{"nihomgo", "日本語"}}) {
    Session session(*engine_);
    Start(session, raw);
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    EXPECT_EQ(GetComposition(command_), expected);
  }
}

TEST_F(TypingCorrectionRegressionTest, CompoundChoiceKeepsTheLiteralStemFirst) {
  for (const auto& [stem, compound, literal] :
       {std::tuple{"yougaku", "yougakubu", "洋楽"},
        std::tuple{"nougaku", "nougakubu", "能楽"}}) {
    SCOPED_TRACE(stem);
    Session edit(*engine_);
    Start(edit, stem);
    ASSERT_TRUE(SendKey("Home", &edit, &command_));
    ASSERT_TRUE(SendKey("Delete", &edit, &command_));
    InsertCharacterChars("ho", &edit, &command_);
    ASSERT_TRUE(SendKey("End", &edit, &command_));
    InsertCharacterChars("bu", &edit, &command_);
    ASSERT_TRUE(SendKey("Space", &edit, &command_));
    ASSERT_TRUE(SendKey("Enter", &edit, &command_));
    ASSERT_EQ(command_.output().result().value(), "法学部");
    ASSERT_NO_FATAL_FAILURE(ChooseCorrection(compound, "法学部"));
    Session repeat(*engine_);
    Start(repeat, compound);
    ASSERT_TRUE(SendKey("Space", &repeat, &command_));
    EXPECT_EQ(GetComposition(command_), "法学部");
    Session other(*engine_);
    Start(other, stem);
    ASSERT_TRUE(SendKey("Space", &other, &command_));
    EXPECT_EQ(GetComposition(command_), literal);
    EXPECT_GE(CandidateId("法学"), 0);
  }
}

TEST_F(TypingCorrectionRegressionTest, GuessKeepsALearnedCorrection) {
  ASSERT_NO_FATAL_FAILURE(ChooseCorrection("kudasia", "ください"));
  ASSERT_NO_FATAL_FAILURE(ChooseCorrection("kudasia", "ください"));
  Session session(*engine_);
  Start(session, "kudasiatoarigatpu");
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  // A guess for the later typo must not bring back the learned mistake.
  bool both_corrected = false;
  for (const auto& word :
       command_.output().all_candidate_words().candidates()) {
    if (word.annotation().description().starts_with("<打ち間違え")) {
      EXPECT_EQ(word.value().find("下し"), std::string::npos) << word.value();
      both_corrected |= word.value() == "くださいとありがとう";
    }
  }
  EXPECT_TRUE(both_corrected);
}

TEST_F(TypingCorrectionRegressionTest, KeepsAnOverlappingVerbIntact) {
  // Two choices on separate conversions confirm an inferred correction.
  ASSERT_NO_FATAL_FAILURE(ChooseCorrection("kudasia", "ください"));
  ASSERT_NO_FATAL_FAILURE(ChooseCorrection("kudasia", "ください"));
  for (const auto& [raw, expected] :
       {std::pair{"kudasia", "ください"},
        std::pair{"okuttekudasia", "送ってください"},
        std::pair{"kudasiau", "下し合う"},
        std::pair{"handanwokudasiau", "判断を下し合う"},
        std::pair{"kudasiawanai", "下し合わない"}}) {
    SCOPED_TRACE(raw);
    Session session(*engine_);
    Start(session, raw);
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    EXPECT_EQ(GetComposition(command_), expected);
    EXPECT_LT(CandidateId("くださいう"), 0);
    EXPECT_LT(CandidateId("くださいわない"), 0);
  }
}

TEST_F(TypingCorrectionRegressionTest, SentenceEndingEditsAreNotTypos) {
  for (const auto& [raw, replacement, edited, original, reading] :
       {std::tuple{"arimasu", "sen", "ありません", "あります", "あります"},
        std::tuple{"tabemasu", "sita", "食べました", "食べます", "たべます"},
        std::tuple{"desu", "sita", "でした", "です", "です"},
        std::tuple{"kareno", "ni", "彼に", "彼の", "かれの"},
        std::tuple{"youna", "ni", "ように", "ような", "ような"},
        std::tuple{"souna", "ni", "そうに", "そうな", "そうな"},
        std::tuple{"tabetai", "katta", "食べたかった", "食べたい",
                   "たべたい"}}) {
    SCOPED_TRACE(raw);
    CommitEditTwice(raw, 1, replacement, edited);
    Session session(*engine_);
    Start(session, raw);
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    EXPECT_EQ(GetComposition(command_), original);
    EXPECT_FALSE(engine_->GetModulesForTesting()
                     .GetUserHistoryStorage()
                     .LookupTypingCorrection(reading));
  }
}

TEST_F(TypingCorrectionRegressionTest, OneTypoKeepsMultipleConfirmedCompounds) {
  CommitEditTwice("nihom", 1, "ngo", "日本語");
  ChooseCorrection("nihom", "日本");
  CommitEditTwice("nihom", 1, "nzin", "日本人");
  auto& history = engine_->GetModulesForTesting().GetUserHistoryStorage();
  ASSERT_TRUE(history.Save());
  ASSERT_TRUE(history.Load());
  for (const auto& [raw, expected] :
       {std::pair{"nihomgo", "日本語"}, std::pair{"nihomzin", "日本人"}}) {
    Session session(*engine_);
    Start(session, raw);
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    EXPECT_EQ(GetComposition(command_), expected);
  }
}

TEST_F(TypingCorrectionRegressionTest, HomophoneEditPreservesChosenSpelling) {
  CommitEditTwice("nihom", 1, "ngo", "日本語");
  ChooseCorrection("nihom", "日本");
  Session edit(*engine_);
  Start(edit, "nihom");
  ASSERT_TRUE(SendKey("Backspace", &edit, &command_));
  InsertCharacterChars("n", &edit, &command_);
  ASSERT_TRUE(SendKey("Space", &edit, &command_));
  const int id = CandidateId("二本");
  ASSERT_GE(id, 0);
  SetSendCommandCommand(commands::SessionCommand::SELECT_CANDIDATE, &command_);
  command_.mutable_input()->mutable_command()->set_id(id);
  ASSERT_TRUE(edit.SendCommand(&command_));
  ASSERT_TRUE(SendKey("Enter", &edit, &command_));
  ASSERT_EQ(command_.output().result().value(), "二本");
  for (const auto& [raw, expected] :
       {std::pair{"nihom", "日本"}, std::pair{"nihomgo", "日本語"}}) {
    Session session(*engine_);
    Start(session, raw);
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    EXPECT_EQ(GetComposition(command_), expected);
  }
}

TEST_F(TypingCorrectionRegressionTest, HidesOnlyTheDisplayedExtendedCandidate) {
  CommitEditTwice("nihom", 1, "ngo", "日本語");
  ChooseCorrection("nihom", "日本");
  for (const auto& [raw, hidden] :
       {std::pair{"nihomdesu", "日本です"}, std::pair{"nihomgo", "日本語"}}) {
    SCOPED_TRACE(raw);
    Session session(*engine_);
    Start(session, raw);
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    ASSERT_EQ(GetComposition(command_), hidden);
    ASSERT_TRUE(SendKey("Ctrl Delete", &session, &command_));
    EXPECT_TRUE(command_.output().consumed());
    Session next(*engine_);
    Start(next, raw);
    ASSERT_TRUE(SendKey("Space", &next, &command_));
    EXPECT_LT(CandidateId(hidden), 0);
    Session stem(*engine_);
    Start(stem, "nihom");
    ASSERT_TRUE(SendKey("Space", &stem, &command_));
    EXPECT_EQ(GetComposition(command_), "日本");
  }
}

TEST_F(TypingCorrectionRegressionTest,
       NativeCorrectionDoesNotLearnMistypedReading) {
  CommitEditTwice("kizuku", 2, "duku", "気づく");
  ChooseCorrection("kizuku", "気づく");
  Session session(*engine_);
  Start(session, "kizuku");
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  ASSERT_EQ(GetComposition(command_), "気づく");
  ASSERT_TRUE(SendKey("Enter", &session, &command_));
  const auto& history = engine_->GetModulesForTesting().GetUserHistoryStorage();
  EXPECT_FALSE(history.Lookup("きずく", "気づく"));
  config_.set_learn_typing_corrections(false);
  Session clean(*engine_);
  Start(clean, "kizu");
  EXPECT_EQ(CandidateId("気づく"), -1);
}

TEST_F(TypingCorrectionRegressionTest,
       EnterOnNativeFirstCandidateDoesNotConfirm) {
  CommitEditTwice("hanaji", 1, "di", "鼻血");
  auto& history = engine_->GetModulesForTesting().GetUserHistoryStorage();
  const auto before = history.LookupTypingCorrection("はなじ");
  ASSERT_TRUE(before && before->pending_confirmation_id);
  Session session(*engine_);
  Start(session, "hanaji");
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  ASSERT_EQ(GetComposition(command_), "鼻血");
  ASSERT_TRUE(SendKey("Enter", &session, &command_));
  const auto after = history.LookupTypingCorrection("はなじ");
  ASSERT_TRUE(after);
  EXPECT_EQ(after->pending_confirmation_id, before->pending_confirmation_id);
  EXPECT_FALSE(history.Lookup("はなじ", "鼻血"));

  Session click(*engine_);
  Start(click, "hanaji");
  ASSERT_TRUE(SendKey("Space", &click, &command_));
  ASSERT_EQ(CandidateId("鼻血"), 0);
  SetSendCommandCommand(commands::SessionCommand::SELECT_CANDIDATE, &command_);
  command_.mutable_input()->mutable_command()->set_id(0);
  ASSERT_TRUE(click.SendCommand(&command_));
  ASSERT_TRUE(SendKey("Enter", &click, &command_));
  const auto confirmed = history.LookupTypingCorrection("はなじ");
  ASSERT_TRUE(confirmed);
  EXPECT_FALSE(confirmed->pending_confirmation_id);
  EXPECT_FALSE(history.Lookup("はなじ", "鼻血"));
}

TEST_F(TypingCorrectionRegressionTest,
       ManualLongVowelCorrectionRequiresChoice) {
  CommitEditTwice("ra-mem", 1, "n", "ラーメン");
  ChooseCorrection("ra-mem", "ラーメン");
  Session session(*engine_);
  Start(session, "ra-mem");
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  EXPECT_EQ(GetComposition(command_), "ラーメン");
}

TEST_F(TypingCorrectionRegressionTest, LearnsCursorEditBeforeLongVowel) {
  Session edit(*engine_);
  Start(edit, "knseiti-mu");
  ASSERT_TRUE(SendKey("Home", &edit, &command_));
  ASSERT_TRUE(SendKey("Right", &edit, &command_));
  InsertCharacterChars("o", &edit, &command_);
  ASSERT_TRUE(SendKey("Space", &edit, &command_));
  ASSERT_TRUE(SendKey("Enter", &edit, &command_));
  ASSERT_EQ(command_.output().result().value(), "混成チーム");

  Session next(*engine_);
  Start(next, "knseiti-mu");
  ASSERT_TRUE(SendKey("Space", &next, &command_));
  const auto& words = command_.output().all_candidate_words();
  ASSERT_GT(words.candidates_size(), 1);
  EXPECT_EQ(words.candidates(1).value(), "混成チーム");
  EXPECT_TRUE(words.candidates(1).annotation().deletable());
  ChooseCorrection("knseiti-mu", "混成チーム");
  Session confirmed(*engine_);
  Start(confirmed, "knseiti-mu");
  ASSERT_TRUE(SendKey("Space", &confirmed, &command_));
  EXPECT_EQ(GetComposition(command_), "混成チーム");
}

TEST_F(TypingCorrectionRegressionTest,
       DeletesOnlySelectedCorrectionFromHistory) {
  CommitEditTwice("nihom", 1, "ngo", "日本語");
  ChooseCorrection("nihom", "日本");
  Session session(*engine_);
  Start(session, "nihom");
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  ASSERT_EQ(GetComposition(command_), "日本");
  SetSendCommandCommand(commands::SessionCommand::DELETE_CANDIDATE_FROM_HISTORY,
                        &command_);
  command_.mutable_input()->mutable_command()->set_id(0);
  ASSERT_TRUE(session.SendCommand(&command_));
  auto& history = engine_->GetModulesForTesting().GetUserHistoryStorage();
  ASSERT_TRUE(history.Save());
  ASSERT_TRUE(history.Load());
  EXPECT_FALSE(history.LookupTypingCorrection("にほm"));
  EXPECT_TRUE(history.Lookup("にほんご", "日本語"));
  Session fresh(*engine_);
  Start(fresh, "nihom");
  ASSERT_TRUE(SendKey("Space", &fresh, &command_));
  EXPECT_NE(GetComposition(command_), "日本");
}

TEST_F(SessionTest, CommitCandidateTypingCorrection) {
  commands::Request request;
  request = *mobile_request_;
  request.set_special_romanji_table(Request::QWERTY_MOBILE_TO_HIRAGANA);

  Segments segments_jueri;
  Segment* segment = segments_jueri.add_segment();
  constexpr absl::string_view kJueri = "じゅえり";
  segment->set_key(kJueri);
  converter::Candidate* candidate = segment->add_candidate();
  candidate->key = "くえり";
  candidate->content_key = candidate->key;
  candidate->value = "クエリ";
  candidate->attributes = converter::Attribute::PARTIALLY_KEY_CONSUMED;
  candidate->consumed_key_size = strings::CharsLen(kJueri);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session, request);

  commands::Command command;
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(segments_jueri), Return(true)));
  InsertCharacterChars("jueri", &session, &command);

  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().preedit().segment_size(), 1);
  EXPECT_EQ(command.output().preedit().segment(0).key(), kJueri);
  EXPECT_EQ(command.output().candidate_window().candidate_size(), 1);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "クエリ");

  // commit partial prediction
  EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
      .WillOnce(DoAll(SetArgPointee<0>(segments_jueri), Return(true)));
  Segments empty_segments;
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(SetArgPointee<1>(empty_segments));
  SetSendCommandCommand(commands::SessionCommand::SUBMIT_CANDIDATE, &command);
  command.mutable_input()->mutable_command()->set_id(0);
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments_jueri), Return(true)));
  session.SendCommand(&command);
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT_AND_KEY("クエリ", "くえり", command);
  EXPECT_FALSE(command.output().has_preedit());
}

TEST_F(SessionTest, MobilePartialPrediction) {
  commands::Request request;
  request = *mobile_request_;
  request.set_special_romanji_table(
      commands::Request::QWERTY_MOBILE_TO_HIRAGANA);

  Segments segments_wata;
  {
    Segment* segment;
    segment = segments_wata.add_segment();
    constexpr absl::string_view kWata = "わた";
    segment->set_key(kWata);
    converter::Candidate* cand1 = AddCandidate(kWata, "綿", segment);
    cand1->attributes = converter::Attribute::PARTIALLY_KEY_CONSUMED;
    cand1->consumed_key_size = strings::CharsLen(kWata);
    converter::Candidate* cand2 = AddCandidate(kWata, kWata, segment);
    cand2->attributes = converter::Attribute::PARTIALLY_KEY_CONSUMED;
    cand2->consumed_key_size = strings::CharsLen(kWata);
  }

  Segments segments_watashino;
  {
    Segment* segment;
    segment = segments_watashino.add_segment();
    constexpr absl::string_view kWatashino = "わたしの";
    segment->set_key(kWatashino);
    converter::Candidate* cand1 = segment->add_candidate();
    cand1->value = "私の";
    cand1->attributes = converter::Attribute::PARTIALLY_KEY_CONSUMED;
    cand1->consumed_key_size = strings::CharsLen(kWatashino);
    converter::Candidate* cand2 = segment->add_candidate();
    cand2->value = kWatashino;
    cand2->attributes = converter::Attribute::PARTIALLY_KEY_CONSUMED;
    cand2->consumed_key_size = strings::CharsLen(kWatashino);
  }

  Segments segments_shino;
  {
    Segment* segment;
    segment = segments_shino.add_segment();
    constexpr absl::string_view kShino = "しの";
    segment->set_key(kShino);
    converter::Candidate* candidate;
    candidate = AddCandidate("しのみや", "四ノ宮", segment);
    candidate->content_key = segment->key();
    candidate->attributes = converter::Attribute::PARTIALLY_KEY_CONSUMED;
    candidate->consumed_key_size = strings::CharsLen(kShino);
    candidate = AddCandidate(kShino, "shino", segment);
  }

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session, request);

  commands::Command command;
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillRepeatedly(
          DoAll(SetArgPointee<1>(segments_watashino), Return(true)));
  InsertCharacterChars("watashino", &session, &command);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "私の");

  // partial suggestion for "わた|しの"
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(segments_wata), Return(true)));
  command.Clear();
  EXPECT_TRUE(session.MoveCursorLeft(&command));
  command.Clear();
  EXPECT_TRUE(session.MoveCursorLeft(&command));
  // partial suggestion candidates
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "綿");

  // commit partial prediction
  EXPECT_CALL(*converter, CommitPartialSuggestionSegmentValue(_, _, _, _, _))
      .WillOnce(DoAll(SetArgPointee<0>(segments_wata), Return(true)));
  SetSendCommandCommand(commands::SessionCommand::SUBMIT_CANDIDATE, &command);
  command.mutable_input()->mutable_command()->set_id(0);
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments_shino), Return(true)));
  session.SendCommand(&command);
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT_AND_KEY("綿", "わた", command);

  // remaining text in preedit
  EXPECT_EQ(command.output().preedit().cursor(), 2);
  EXPECT_SINGLE_SEGMENT("しの", command);

  // Suggestion for new text fills the candidates.
  EXPECT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "四ノ宮");
}

TEST_F(SessionTest, ToggleAlphanumericMode) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  {
    InsertCharacterChars("a", &session, &command);
    EXPECT_EQ(GetComposition(command), "あ");
    EXPECT_TRUE(command.output().has_mode());
    EXPECT_EQ(command.output().mode(), commands::HIRAGANA);

    command.Clear();
    session.ToggleAlphanumericMode(&command);
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);
    InsertCharacterChars("a", &session, &command);
    EXPECT_EQ(GetComposition(command), "あa");
    EXPECT_TRUE(command.output().has_mode());
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

    command.Clear();
    session.ToggleAlphanumericMode(&command);
    InsertCharacterChars("a", &session, &command);
    EXPECT_EQ(GetComposition(command), "あaあ");
    EXPECT_TRUE(command.output().has_mode());
    EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
  }

  {
    // ToggleAlphanumericMode on Precomposition mode should work.
    command.Clear();
    session.EditCancel(&command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_TRUE(command.output().has_mode());
    EXPECT_EQ(command.output().mode(), commands::HIRAGANA);

    session.ToggleAlphanumericMode(&command);
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);
    InsertCharacterChars("a", &session, &command);
    EXPECT_EQ(GetComposition(command), "a");
    EXPECT_TRUE(command.output().has_mode());
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);
  }

  {
    // A single "n" on Hiragana mode should not converted to "ん" for
    // the compatibility with MS-IME.
    command.Clear();
    session.EditCancel(&command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_TRUE(command.output().has_mode());
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

    session.ToggleAlphanumericMode(&command);
    EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
    InsertCharacterChars("n", &session, &command);  // on Hiragana mode
    EXPECT_EQ(GetComposition(command), "n");

    command.Clear();
    session.ToggleAlphanumericMode(&command);
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);
    InsertCharacterChars("a", &session, &command);  // on Half ascii mode.
    EXPECT_EQ(GetComposition(command), "na");
  }

  {
    // ToggleAlphanumericMode should work even when it is called in
    // the conversion state.
    command.Clear();
    session.EditCancel(&command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_TRUE(command.output().has_mode());
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

    session.CompositionModeHiragana(&command);
    InsertCharacterChars("a", &session, &command);  // on Hiragana mode
    EXPECT_EQ(GetComposition(command), "あ");

    Segments segments;
    SetAiueo(&segments);
    const ConversionRequest request = CreateConversionRequest(session);
    FillT13Ns(request, &segments);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

    command.Clear();
    session.Convert(&command);

    EXPECT_EQ(GetComposition(command), "あいうえお");

    command.Clear();
    session.ToggleAlphanumericMode(&command);
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

    command.Clear();
    session.Commit(&command);

    InsertCharacterChars("a", &session, &command);  // on Half ascii mode.
    EXPECT_EQ(GetComposition(command), "a");
  }
}

TEST_F(SessionTest, InsertSpace) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  commands::KeyEvent space_key;
  space_key.set_special_key(commands::KeyEvent::SPACE);

  // Default should be FULL_WIDTH.
  *command.mutable_input()->mutable_key() = space_key;
  EXPECT_TRUE(session.InsertSpace(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_RESULT("　", command);  // Full-width space

  // Change the setting to HALF_WIDTH.
  config::Config config;
  config.set_space_character_form(config::Config::FUNDAMENTAL_HALF_WIDTH);
  session.SetConfig(config);
  command.Clear();
  *command.mutable_input()->mutable_key() = space_key;
  EXPECT_TRUE(session.InsertSpace(&command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());

  // Change the setting to FULL_WIDTH.
  config.set_space_character_form(config::Config::FUNDAMENTAL_FULL_WIDTH);
  session.SetConfig(config);
  command.Clear();
  *command.mutable_input()->mutable_key() = space_key;
  EXPECT_TRUE(session.InsertSpace(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_RESULT("　", command);  // Full-width space
}

TEST_F(SessionTest, InsertSpaceToggled) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  commands::KeyEvent space_key;
  space_key.set_special_key(commands::KeyEvent::SPACE);

  // Default should be FULL_WIDTH.  So the toggled space should be
  // half-width.
  *command.mutable_input()->mutable_key() = space_key;
  EXPECT_TRUE(session.InsertSpaceToggled(&command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());

  // Change the setting to HALF_WIDTH.
  config::Config config;
  config.set_space_character_form(config::Config::FUNDAMENTAL_HALF_WIDTH);
  session.SetConfig(config);
  command.Clear();
  *command.mutable_input()->mutable_key() = space_key;
  EXPECT_TRUE(session.InsertSpaceToggled(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_RESULT("　", command);  // Full-width space

  // Change the setting to FULL_WIDTH.
  config.set_space_character_form(config::Config::FUNDAMENTAL_FULL_WIDTH);
  session.SetConfig(config);
  command.Clear();
  *command.mutable_input()->mutable_key() = space_key;
  EXPECT_TRUE(session.InsertSpaceToggled(&command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());
}

TEST_F(SessionTest, InsertSpaceHalfWidth) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  commands::KeyEvent space_key;
  space_key.set_special_key(commands::KeyEvent::SPACE);

  *command.mutable_input()->mutable_key() = space_key;
  EXPECT_TRUE(session.InsertSpaceHalfWidth(&command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());

  EXPECT_TRUE(SendKey("a", &session, &command));
  EXPECT_EQ(GetComposition(command), "あ");

  command.Clear();
  EXPECT_TRUE(session.InsertSpaceHalfWidth(&command));
  EXPECT_EQ(GetComposition(command), "あ ");

  {  // Convert "あ " with dummy conversions.
    Segments segments;
    segments.add_segment()->add_candidate()->value = "亜 ";
    const ConversionRequest request = CreateConversionRequest(session);
    FillT13Ns(request, &segments);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

    command.Clear();
    EXPECT_TRUE(session.Convert(&command));
  }

  command.Clear();
  EXPECT_TRUE(session.InsertSpaceHalfWidth(&command));
  EXPECT_EQ(command.output().result().value(), "亜  ");
  EXPECT_EQ(GetComposition(command), "");
}

TEST_F(SessionTest, InsertSpaceFullWidth) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  commands::KeyEvent space_key;
  space_key.set_special_key(commands::KeyEvent::SPACE);

  *command.mutable_input()->mutable_key() = space_key;
  EXPECT_TRUE(session.InsertSpaceFullWidth(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_RESULT("　", command);  // Full-width space

  EXPECT_TRUE(SendKey("a", &session, &command));
  EXPECT_EQ(GetComposition(command), "あ");

  command.Clear();
  *command.mutable_input()->mutable_key() = space_key;
  EXPECT_TRUE(session.InsertSpaceFullWidth(&command));
  EXPECT_EQ(GetComposition(command), "あ　");  // full-width space

  {  // Convert "あ　" (full-width space) with dummy conversions.
    Segments segments;
    segments.add_segment()->add_candidate()->value = "亜　";
    const ConversionRequest request = CreateConversionRequest(session);
    FillT13Ns(request, &segments);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

    command.Clear();
    EXPECT_TRUE(session.Convert(&command));
  }

  command.Clear();
  *command.mutable_input()->mutable_key() = space_key;
  EXPECT_TRUE(session.InsertSpaceFullWidth(&command));
  EXPECT_EQ(command.output().result().value(), "亜　　");
  EXPECT_EQ(GetComposition(command), "");
}

TEST_F(SessionTest, InsertSpaceWithCompositionMode) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  // First, test against http://b/6027559
  config::Config config;
  {
    constexpr absl::string_view kCustomKeymapTable =
        "status\tkey\tcommand\n"
        "Precomposition\tSpace\tInsertSpace\n"
        "Composition\tSpace\tInsertSpace\n";
    config.set_session_keymap(config::Config::CUSTOM);
    config.set_custom_keymap_table(kCustomKeymapTable);
  }
  {
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);

    commands::Command command;
    EXPECT_TRUE(TestSendKeyWithMode("Space", commands::HALF_KATAKANA, &session,
                                    &command));
    EXPECT_FALSE(command.output().consumed());
    EXPECT_TRUE(
        SendKeyWithMode("Space", commands::HALF_KATAKANA, &session, &command));
    // In this case, space key event should not be consumed.
    EXPECT_FALSE(command.output().consumed());
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  }
  {
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);

    commands::Command command;
    EXPECT_TRUE(TestSendKey("a", &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_TRUE(SendKey("a", &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_PREEDIT("あ", command);
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);

    EXPECT_TRUE(TestSendKeyWithMode("Space", commands::HALF_KATAKANA, &session,
                                    &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_TRUE(
        SendKeyWithMode("Space", commands::HALF_KATAKANA, &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_PREEDIT("あ ", command);
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  }

  {
    constexpr absl::string_view kCustomKeymapTable =
        "status\tkey\tcommand\n"
        "Precomposition\tSpace\tInsertAlternateSpace\n"
        "Composition\tSpace\tInsertAlternateSpace\n";
    config.set_session_keymap(config::Config::CUSTOM);
    config.set_custom_keymap_table(kCustomKeymapTable);
  }
  {
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);

    commands::Command command;
    EXPECT_TRUE(TestSendKeyWithMode("Space", commands::HALF_KATAKANA, &session,
                                    &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_TRUE(
        SendKeyWithMode("Space", commands::HALF_KATAKANA, &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_RESULT("　", command);
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
    EXPECT_EQ(command.output().mode(), commands::HALF_KATAKANA);
  }
  {
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);

    commands::Command command;
    EXPECT_TRUE(TestSendKey("a", &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_TRUE(SendKey("a", &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_PREEDIT("あ", command);
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);

    EXPECT_TRUE(TestSendKeyWithMode("Space", commands::HALF_KATAKANA, &session,
                                    &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_TRUE(
        SendKeyWithMode("Space", commands::HALF_KATAKANA, &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_PREEDIT("あ　", command);  // Full-width space
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  }

  // Second, the 1st case filed in http://b/2936141
  {
    constexpr absl::string_view kCustomKeymapTable =
        "status\tkey\tcommand\n"
        "Precomposition\tSpace\tInsertSpace\n"
        "Composition\tSpace\tInsertSpace\n";
    config.set_session_keymap(config::Config::CUSTOM);
    config.set_custom_keymap_table(kCustomKeymapTable);

    config.set_space_character_form(config::Config::FUNDAMENTAL_FULL_WIDTH);
  }
  {
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);

    commands::Command command;
    EXPECT_TRUE(
        TestSendKeyWithMode("Space", commands::HALF_ASCII, &session, &command));
    EXPECT_TRUE(command.output().consumed());
    command.Clear();
    EXPECT_TRUE(
        SendKeyWithMode("Space", commands::HALF_ASCII, &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_RESULT("　", command);
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);
  }
  {
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);

    commands::Command command;
    EXPECT_TRUE(
        TestSendKeyWithMode("a", commands::HALF_ASCII, &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_TRUE(SendKeyWithMode("a", commands::HALF_ASCII, &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_PREEDIT("a", command);
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

    EXPECT_TRUE(
        TestSendKeyWithMode("Space", commands::HALF_ASCII, &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_TRUE(
        SendKeyWithMode("Space", commands::HALF_ASCII, &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_PREEDIT("a　", command);  // Full-width space
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);
  }

  // Finally, the 2nd case filed in http://b/2936141
  {
    constexpr absl::string_view kCustomKeymapTable =
        "status\tkey\tcommand\n"
        "Precomposition\tSpace\tInsertSpace\n"
        "Composition\tSpace\tInsertSpace\n";
    config.set_session_keymap(config::Config::CUSTOM);
    config.set_custom_keymap_table(kCustomKeymapTable);

    config.set_space_character_form(config::Config::FUNDAMENTAL_HALF_WIDTH);
  }
  {
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);

    commands::Command command;
    EXPECT_TRUE(
        TestSendKeyWithMode("Space", commands::FULL_ASCII, &session, &command));
    EXPECT_FALSE(command.output().consumed());
    EXPECT_TRUE(
        SendKeyWithMode("Space", commands::FULL_ASCII, &session, &command));
    EXPECT_FALSE(command.output().consumed());
  }
  {
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);

    commands::Command command;
    EXPECT_TRUE(
        TestSendKeyWithMode("a", commands::FULL_ASCII, &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_TRUE(SendKeyWithMode("a", commands::FULL_ASCII, &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_PREEDIT("ａ", command);
    EXPECT_EQ(command.output().mode(), commands::FULL_ASCII);

    EXPECT_TRUE(
        TestSendKeyWithMode("Space", commands::FULL_ASCII, &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_TRUE(
        SendKeyWithMode("Space", commands::FULL_ASCII, &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_PREEDIT("ａ ", command);
    EXPECT_EQ(command.output().mode(), commands::FULL_ASCII);
  }
}

TEST_F(SessionTest, InsertSpaceWithCustomKeyBinding) {
  // This is a unittest against http://b/5872031
  config::Config config;
  constexpr absl::string_view kCustomKeymapTable =
      "status\tkey\tcommand\n"
      "Precomposition\tSpace\tInsertSpace\n"
      "Precomposition\tShift Space\tInsertSpace\n";
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(kCustomKeymapTable);
  config.set_space_character_form(config::Config::FUNDAMENTAL_HALF_WIDTH);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
  session.SetConfig(config);
  session.SetKeyMapManager(key_map_manager);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  // A plain space key event dispatched to InsertHalfSpace should be consumed.
  SetUndoContext(&session, converter.get());
  EXPECT_TRUE(TestSendKey("Space", &session, &command));
  EXPECT_FALSE(command.output().consumed());  // should not be consumed.
  // A probe must not invalidate the previously committed text's Undo context.
  EXPECT_TRUE(TryUndoAndAssertSuccess(&session));

  SetUndoContext(&session, converter.get());
  EXPECT_TRUE(SendKey("Space", &session, &command));
  EXPECT_FALSE(command.output().consumed());  // should not be consumed.
  EXPECT_TRUE(TryUndoAndAssertDoNothing(&session));

  // A space key event with any modifier key dispatched to InsertHalfSpace
  // should be consumed.
  SetUndoContext(&session, converter.get());
  EXPECT_TRUE(TestSendKey("Shift Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  // It is OK not to check |TryUndoAndAssertDoNothing| here because this
  // (test) send key event is actually *consumed*.

  EXPECT_TRUE(SendKey("Shift Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_RESULT(" ", command);
  EXPECT_TRUE(TryUndoAndAssertDoNothing(&session));
}

TEST_F(SessionTest,
       ReconvertSelectionOrInsertSpaceCommitsHalfWidthFallback) {
  config::Config config;
  constexpr absl::string_view kCustomKeymapTable =
      "status\tkey\tcommand\n"
      "Precomposition\tSpace\tReconvertSelectionOrInsertSpace\n";
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(kCustomKeymapTable);
  config.set_space_character_form(config::Config::FUNDAMENTAL_HALF_WIDTH);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
  session.SetConfig(config);
  session.SetKeyMapManager(key_map_manager);
  InitSessionToPrecomposition(&session);

  commands::Command command;

  // TestSendKey must reserve the physical Space for the TSF client so it can
  // inspect the application selection.
  EXPECT_TRUE(TestSendKey("Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_FALSE(command.output().has_callback());

  // The physical key is reserved by TestSendKey, so the fallback must carry
  // an explicit half-width space result instead of relying on pass-through.
  EXPECT_TRUE(SendKey("Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT(" ", command);
  ASSERT_TRUE(command.output().has_callback());
  ASSERT_TRUE(command.output().callback().has_session_command());
  EXPECT_EQ(command.output().callback().session_command().type(),
            commands::SessionCommand::RECONVERT_SELECTION_OR_INSERT_SPACE);
}

TEST_F(SessionTest,
       ReconvertSequenceCommitsHalfWidthSpaceFallback) {
  config::Config config;
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Precomposition\tSpace\t"
      "ReconvertSelectionOrInsertSpace|Delay(700)|Cancel\n");
  config.set_space_character_form(config::Config::FUNDAMENTAL_HALF_WIDTH);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
  InitSessionToPrecomposition(&session);

  commands::Command command;
  // TestSendKey reserves the key so that TSF can check the selection.
  EXPECT_TRUE(TestSendKey("Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());

  // If no text is selected, TSF applies the explicitly committed fallback;
  // delaying the later step must not swallow the half-width space.
  EXPECT_TRUE(SendKey("Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT(" ", command);
  ASSERT_TRUE(command.output().has_callback());
  EXPECT_EQ(command.output().callback().session_command().type(),
            commands::SessionCommand::RECONVERT_SELECTION_OR_INSERT_SPACE);
  EXPECT_FALSE(command.output().has_command_sequence_resume_generation());
}

TEST_F(SessionTest, ReconvertSelectionOrInsertSpaceCommitsFullWidthFallback) {
  config::Config config;
  constexpr absl::string_view kCustomKeymapTable =
      "status\tkey\tcommand\n"
      "Precomposition\tSpace\tReconvertSelectionOrInsertSpace\n";
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(kCustomKeymapTable);
  config.set_space_character_form(config::Config::FUNDAMENTAL_FULL_WIDTH);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
  InitSessionToPrecomposition(&session);

  commands::Command command;
  EXPECT_TRUE(TestSendKey("Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_TRUE(SendKey("Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT("　", command);
  ASSERT_TRUE(command.output().has_callback());
  ASSERT_TRUE(command.output().callback().has_session_command());
  EXPECT_EQ(command.output().callback().session_command().type(),
            commands::SessionCommand::RECONVERT_SELECTION_OR_INSERT_SPACE);
}

TEST_F(SessionTest, DelaySequencePreservesPhysicalSpacePassThrough) {
  config::Config config;
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Precomposition\tSpace\tInsertHalfSpace|Delay(700)|IMEOn\n");
  config.set_space_character_form(config::Config::FUNDAMENTAL_HALF_WIDTH);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
  InitSessionToPrecomposition(&session);

  commands::Command command;
  EXPECT_TRUE(SendKey("Space", &session, &command));
  EXPECT_FALSE(command.output().consumed());
  ASSERT_TRUE(command.output().has_callback());
  ASSERT_TRUE(command.output().callback().has_session_command());
  EXPECT_EQ(command.output().callback().session_command().type(),
            commands::SessionCommand::RESUME_COMMAND_SEQUENCE);
  ASSERT_TRUE(command.output().callback().has_delay_millisec());
  EXPECT_EQ(command.output().callback().delay_millisec(), 700);
}

TEST_F(SessionTest, StaleKeymapResumePreservesNewComposition) {
  config::Config config;
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Precomposition\tCtrl Space\tIMEOn|Delay(700)|IMEOn\n");

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
  InitSessionToPrecomposition(&session);

  commands::Command command;
  ASSERT_TRUE(SendKey("Ctrl Space", &session, &command));
  ASSERT_TRUE(command.output().has_callback());
  const commands::SessionCommand old_resume =
      command.output().callback().session_command();
  ASSERT_EQ(old_resume.type(),
            commands::SessionCommand::RESUME_COMMAND_SEQUENCE);

  // A fresh physical key invalidates the preceding continuation.
  ASSERT_TRUE(SendKey("a", &session, &command));
  ASSERT_TRUE(command.output().has_preedit());
  const commands::Preedit current = command.output().preedit();

  command.Clear();
  command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
  *command.mutable_input()->mutable_command() = old_resume;
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().consumed());
  ASSERT_TRUE(command.output().has_preedit());
  EXPECT_EQ(command.output().preedit().SerializeAsString(),
            current.SerializeAsString());
}

TEST_F(SessionTest, MouseCandidateSelectionCancelsDelayedKeymapSequence) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  const ConversionRequest request = CreateConversionRequest(session);
  Segments segments;
  SetAiueo(&segments);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  ASSERT_TRUE(session.ConvertNext(&command));

  SessionTestPeer peer(session);
  peer.pending_command_sequence_() = {"Cancel"};
  peer.pending_command_sequence_key_() = "あいうえお";
  peer.command_sequence_generation_() = 42;

  // Candidate-window mouse actions arrive as SEND_COMMAND rather than SEND_KEY.
  SetSendCommandCommand(commands::SessionCommand::SELECT_CANDIDATE, &command);
  command.mutable_input()->mutable_command()->set_id(
      -(transliteration::HALF_KATAKANA + 1));
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_PREEDIT("ｱｲｳｴｵ", command);
  EXPECT_TRUE(peer.pending_command_sequence_().empty());
  EXPECT_NE(peer.command_sequence_generation_(), 42);

  // Simulate a delayed callback arriving after candidate selection.
  command.Clear();
  command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
  commands::SessionCommand* resume = command.mutable_input()->mutable_command();
  resume->set_type(commands::SessionCommand::RESUME_COMMAND_SEQUENCE);
  resume->set_command_sequence_generation(42);
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_PREEDIT("ｱｲｳｴｵ", command);

  // Candidate highlighting must also cancel a macro without a physical key.
  peer.pending_command_sequence_() = {"Cancel"};
  peer.pending_command_sequence_key_() = "あいうえお";
  peer.command_sequence_generation_() = 50;
  SetSendCommandCommand(commands::SessionCommand::HIGHLIGHT_CANDIDATE, &command);
  command.mutable_input()->mutable_command()->set_id(
      -(transliteration::FULL_KATAKANA + 1));
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(peer.pending_command_sequence_().empty());
  EXPECT_NE(peer.command_sequence_generation_(), 50);
}

TEST_F(SessionTest, StaleKeymapResumeKeepsVisibleZenzSurface) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToConversionWithAiueo(&session, converter.get());
  SessionTestPeer peer(session);
  peer.live_conversion_active_() = true;
  peer.live_conversion_key_() = "あいうえお";
  peer.live_conversion_preedit_() = "あいうえお";
  peer.live_conversion_value_() = "あいうえお";
  peer.zenz_live_visible_generation_() = 1;
  peer.zenz_live_key_() = "あいうえお";
  peer.zenz_live_value_() = "愛上尾";
  peer.zenz_live_mozc_value_() = "あいうえお";

  commands::Command command;
  command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
  auto* resume = command.mutable_input()->mutable_command();
  resume->set_type(commands::SessionCommand::RESUME_COMMAND_SEQUENCE);
  resume->set_command_sequence_generation(42);  // No such pending sequence.
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_PREEDIT("愛上尾", command);
}

TEST_F(SessionTest, ZenzConversionCustomRevertPreservesMozcPreedit) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Conversion\tCtrl Space\tConvertNext\n"
      "ZenzConversion\tCtrl Space\tRevertZenzToMozc\n",
      &session);
  config::Config config = session.context().GetConfig();
  config.set_use_live_conversion(false);
  session.SetConfig(config);
  InitSessionToConversionWithAiueo(&session, converter.get());

  SessionTestPeer peer(session);
  peer.live_conversion_active_() = true;
  peer.live_conversion_key_() = "あいうえお";
  peer.live_conversion_preedit_() = "あいうえお";
  peer.live_conversion_value_() = "あいうえお";
  peer.zenz_live_visible_generation_() = 1;
  peer.zenz_live_key_() = "あいうえお";
  peer.zenz_live_value_() = "愛上尾";
  peer.zenz_live_mozc_value_() = "あいうえお";

  commands::Command command;
  ASSERT_TRUE(SendKey("Ctrl Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_FALSE(peer.live_conversion_active_());
  EXPECT_TRUE(peer.zenz_live_key_().empty());
  EXPECT_PREEDIT("あいうえお", command);
}

TEST_F(SessionTest, ZenzRevertPreservesLiveStateWhenEnabled) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Conversion\tSpace\tConvertNext\n"
      "Conversion\tBackspace\tCancel\n"
      "LiveConversion\tBackspace\tBackspace\n"
      "ZenzConversion\tSpace\tRevertZenzToMozc\n",
      &session);
  config::Config config = session.context().GetConfig();
  config.set_use_live_conversion(true);
  // Construct the deterministic ordinary-conversion fixture before enabling
  // automatic live conversion; Titiq product defaults enable live mode.
  config::Config setup_config = config;
  setup_config.set_use_live_conversion(false);
  session.SetConfig(setup_config);
  InitSessionToConversionWithAiueo(&session, converter.get());
  session.SetConfig(config);

  SessionTestPeer peer(session);
  peer.live_conversion_active_() = true;
  peer.live_conversion_key_() = "あいうえお";
  peer.live_conversion_preedit_() = "あいうえお";
  peer.live_conversion_value_() = "あいうえお";
  peer.zenz_live_visible_generation_() = 1;
  peer.zenz_live_key_() = "あいうえお";
  peer.zenz_live_value_() = "愛上尾";
  peer.zenz_live_mozc_value_() = "あいうえお";

  commands::Command command;
  ASSERT_TRUE(SendKey("Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_TRUE(peer.live_conversion_active_());
  EXPECT_TRUE(command.output().live_conversion());
  EXPECT_TRUE(peer.zenz_live_key_().empty());
  EXPECT_EQ(peer.live_conversion_key_(), "あいうえお");
  EXPECT_PREEDIT("あいうえお", command);
}

TEST_F(SessionTest, ZenzRevertPhysicalBackspaceWithLiveOnHoldsDisplay) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Conversion\tSpace\tConvertNext\n"
      "Conversion\tBackspace\tCancel\n"
      "LiveConversion\tBackspace\tBackspace\n"
      "ZenzConversion\tSpace\tRevertZenzToMozc\n",
      &session);
  config::Config config = session.context().GetConfig();
  config.set_use_live_conversion(true);
  config.set_use_zenz_live_correction(false);
  config.set_live_conversion_min_key_length(1);
  // Construct the deterministic ordinary-conversion fixture before enabling
  // automatic live conversion; Titiq product defaults enable live mode.
  config::Config setup_config = config;
  setup_config.set_use_live_conversion(false);
  session.SetConfig(setup_config);
  InitSessionToConversionWithAiueo(&session, converter.get());
  session.SetConfig(config);

  SessionTestPeer peer(session);
  peer.live_conversion_active_() = true;
  peer.live_conversion_key_() = "あいうえお";
  peer.live_conversion_preedit_() = "あいうえお";
  peer.live_conversion_value_() = "あいうえお";
  peer.zenz_live_visible_generation_() = 1;
  peer.zenz_live_key_() = "あいうえお";
  peer.zenz_live_value_() = "愛上尾";
  peer.zenz_live_mozc_value_() = "あいうえお";

  commands::Command command;
  ASSERT_TRUE(SendKey("Space", &session, &command));
  ASSERT_TRUE(peer.live_conversion_active_());

  Segments edited_segments;
  Segment* segment = edited_segments.add_segment();
  segment->set_key("あいうえ");
  AddCandidate("あいうえ", "愛上", segment);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(edited_segments), Return(true)));

  ASSERT_TRUE(SendKey("Backspace", &session, &command));
  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "あいうえ");
  EXPECT_TRUE(peer.live_conversion_active_());
  EXPECT_TRUE(command.output().live_conversion());
  // Nothing is converted on screen while the reading is cut: no word shown
  // (愛上尾) is left whole, so the reading left is kana, not Mozc's 愛上.
  EXPECT_PREEDIT("あいうえ", command);
}

TEST_F(SessionTest, ExplicitLiveBackspaceCancelOverridesLegacyPhysicalKey) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Conversion\tBackspace\tCancel\n"
      "LiveConversion\tBackspace\tCancel\n",
      &session);
  config::Config config = session.context().GetConfig();
  config.set_use_live_conversion(true);
  // Construct the deterministic ordinary-conversion fixture before enabling
  // automatic live conversion; Titiq product defaults enable live mode.
  config::Config setup_config = config;
  setup_config.set_use_live_conversion(false);
  session.SetConfig(setup_config);
  InitSessionToConversionWithAiueo(&session, converter.get());
  session.SetConfig(config);
  SessionTestPeer peer(session);
  peer.live_conversion_active_() = true;
  commands::Command command;
  ASSERT_TRUE(SendKey("Backspace", &session, &command));
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "あいうえお");
}

TEST_F(SessionTest, ZenzRevertPhysicalBackspaceWithLiveOffCancels) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Conversion\tSpace\tConvertNext\n"
      "Conversion\tBackspace\tCancel\n"
      "ZenzConversion\tSpace\tRevertZenzToMozc\n",
      &session);
  config::Config config = session.context().GetConfig();
  config.set_use_live_conversion(false);
  session.SetConfig(config);
  InitSessionToConversionWithAiueo(&session, converter.get());
  SessionTestPeer peer(session);
  peer.live_conversion_active_() = true;
  peer.live_conversion_key_() = "あいうえお";
  peer.live_conversion_preedit_() = "あいうえお";
  peer.live_conversion_value_() = "あいうえお";
  peer.zenz_live_visible_generation_() = 1;
  peer.zenz_live_key_() = "あいうえお";
  peer.zenz_live_value_() = "愛上尾";
  peer.zenz_live_mozc_value_() = "あいうえお";
  commands::Command command;
  ASSERT_TRUE(SendKey("Space", &session, &command));
  EXPECT_FALSE(peer.live_conversion_active_());
  ASSERT_TRUE(SendKey("Backspace", &session, &command));
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  EXPECT_PREEDIT("あいうえお", command);
}

TEST_F(SessionTest, ZenzConversionFallsBackToOrdinaryConversionBinding) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Conversion\tCtrl Enter\tCommit\n"
      "ZenzConversion\tCtrl Space\tRevertZenzToMozc\n",
      &session);
  InitSessionToConversionWithAiueo(&session, converter.get());

  SessionTestPeer peer(session);
  peer.live_conversion_active_() = true;
  peer.live_conversion_key_() = "あいうえお";
  peer.live_conversion_preedit_() = "あいうえお";
  peer.live_conversion_value_() = "あいうえお";
  peer.zenz_live_visible_generation_() = 1;
  peer.zenz_live_key_() = "あいうえお";
  peer.zenz_live_value_() = "愛上尾";
  peer.zenz_live_mozc_value_() = "あいうえお";

  commands::Command command;
  ASSERT_TRUE(SendKey("Ctrl Enter", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT_AND_KEY("愛上尾", "あいうえお", command);
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
}

TEST_F(SessionTest, ZenzConversionSpaceBackspaceEditsUnderlyingReading) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Conversion\tSpace\tConvertNext\n"
      "Conversion\tBackspace\tCancel\n"
      "ZenzConversion\tSpace\tBackspace\n",
      &session);
  InitSessionToConversionWithAiueo(&session, converter.get());

  SessionTestPeer peer(session);
  peer.live_conversion_active_() = true;
  peer.live_conversion_key_() = "あいうえお";
  peer.live_conversion_preedit_() = "あいうえお";
  peer.live_conversion_value_() = "あいうえお";
  peer.zenz_live_visible_generation_() = 1;
  peer.zenz_live_key_() = "あいうえお";
  peer.zenz_live_value_() = "愛上尾";
  peer.zenz_live_mozc_value_() = "あいうえお";

  commands::Command command;
  ASSERT_TRUE(SendKey("Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "あいうえ");
  EXPECT_TRUE(peer.zenz_live_key_().empty());
  EXPECT_PREEDIT("あいうえ", command);
}

TEST_F(SessionTest, ZenzConversionPhysicalBackspaceExplicitCommitWins) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Conversion\tBackspace\tCancel\n"
      "ZenzConversion\tBackspace\tCommit\n",
      &session);
  InitSessionToConversionWithAiueo(&session, converter.get());

  SessionTestPeer peer(session);
  peer.live_conversion_active_() = true;
  peer.live_conversion_key_() = "あいうえお";
  peer.live_conversion_preedit_() = "あいうえお";
  peer.live_conversion_value_() = "あいうえお";
  peer.zenz_live_visible_generation_() = 1;
  peer.zenz_live_key_() = "あいうえお";
  peer.zenz_live_value_() = "愛上尾";
  peer.zenz_live_mozc_value_() = "あいうえお";

  commands::Command command;
  ASSERT_TRUE(SendKey("Backspace", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT_AND_KEY("愛上尾", "あいうえお", command);
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
}

TEST_F(SessionTest, ZenzConversionDefaultPhysicalBackspaceCancelsNonLiveOrigin) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Conversion\tBackspace\tCancel\n",
      &session);
  config::Config config = session.context().GetConfig();
  config.set_use_live_conversion(false);
  session.SetConfig(config);
  InitSessionToConversionWithAiueo(&session, converter.get());

  SessionTestPeer peer(session);
  peer.live_conversion_active_() = true;
  peer.live_conversion_key_() = "あいうえお";
  peer.live_conversion_preedit_() = "あいうえお";
  peer.live_conversion_value_() = "あいうえお";
  peer.zenz_live_visible_generation_() = 1;
  peer.zenz_live_key_() = "あいうえお";
  peer.zenz_live_value_() = "愛上尾";
  peer.zenz_live_mozc_value_() = "あいうえお";

  commands::Command command;
  ASSERT_TRUE(SendKey("Backspace", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "あいうえお");
  EXPECT_PREEDIT("あいうえお", command);
  EXPECT_FALSE(command.output().has_result());
}

// A visible Zenz correction inherited from live conversion must edit the
// underlying reading, rather than cancel the complete conversion.
TEST_F(SessionTest, ZenzConversionVisibleLiveOriginBackspaceEditsReading) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Conversion\tBackspace\tCancel\n"
      "LiveConversion\tBackspace\tBackspace\n",
      &session);
  config::Config config = session.context().GetConfig();
  config.set_use_live_conversion(false);
  session.SetConfig(config);
  InitSessionToConversionWithAiueo(&session, converter.get());
  config.set_use_live_conversion(true);
  session.SetConfig(config);

  SessionTestPeer peer(session);
  peer.live_conversion_active_() = true;
  peer.live_conversion_key_() = "あいうえお";
  peer.live_conversion_preedit_() = "あいうえお";
  peer.live_conversion_value_() = "あいうえお";
  peer.zenz_live_visible_generation_() = 1;
  peer.zenz_live_key_() = "あいうえお";
  peer.zenz_live_value_() = "愛上尾";
  peer.zenz_live_mozc_value_() = "あいうえお";

  Segments edited_segments;
  Segment* segment = edited_segments.add_segment();
  segment->set_key("あいうえ");
  AddCandidate("あいうえ", "愛上", segment);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(edited_segments), Return(true)));

  commands::Command command;
  ASSERT_TRUE(SendKey("Backspace", &session, &command));
  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "あいうえ");
  EXPECT_TRUE(peer.live_conversion_active_());
  EXPECT_TRUE(command.output().live_conversion());
  // Nothing is converted on screen while the reading is cut: no word shown
  // (愛上尾) is left whole, so the reading left is kana, not Mozc's 愛上.
  EXPECT_PREEDIT("あいうえ", command);
}

// Exercise the public key dispatch and the normal live-conversion startup.
// The Zenz network boundary is replaced with a deterministic response;
// live_conversion_active_ is not manually assigned.
TEST_F(SessionTest, ActualLiveInputZenzReplyRevertThenPhysicalBackspace) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_use_zenz_live_correction(true);
  config.set_zenz_live_correction_min_key_length(2);
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Conversion\tBackspace\tCancel\n"
      "LiveConversion\tBackspace\tBackspace\n"
      "ZenzConversion\tSpace\tRevertZenzToMozc\n");
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
  SessionTestPeer peer(session);

  Segments first_segments;
  Segment* first = first_segments.add_segment();
  first->set_key("あ");
  AddCandidate("あ", "亜", first);
  Segments second_segments;
  Segment* second = second_segments.add_segment();
  second->set_key("あい");
  AddCandidate("あい", "愛", second);
  // With a one-character live minimum, both physical input steps convert.
  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(2)
      .WillOnce(DoAll(SetArgPointee<1>(first_segments), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(second_segments), Return(true)));

  commands::Command command;
  InsertCharacterString("あい", "ai", &session, &command);
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  ASSERT_TRUE(peer.live_conversion_active_());
  ASSERT_TRUE(command.output().zenz_live_correction_pending());
  Mock::VerifyAndClearExpectations(converter.get());

  ZenzLiveResponse response;
  response.ok = true;
  response.value = "亜衣";
  command.Clear();
  ASSERT_TRUE(peer.ShowZenzLiveFix(response.value, std::vector<size_t>(), &command));
  EXPECT_PREEDIT("亜衣", command);

  ASSERT_TRUE(SendKey("Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_TRUE(command.output().live_conversion());
  EXPECT_PREEDIT("愛", command);
  ASSERT_TRUE(peer.live_conversion_active_());
  EXPECT_TRUE(peer.zenz_live_key_().empty());

  Segments edited_segments;
  Segment* edited = edited_segments.add_segment();
  edited->set_key("あ");
  AddCandidate("あ", "亜", edited);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(edited_segments), Return(true)));
  ASSERT_TRUE(SendKey("Backspace", &session, &command));
  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "あ");
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_TRUE(peer.live_conversion_active_());
  EXPECT_TRUE(command.output().live_conversion());
  // 愛 is no longer whole: the reading left is kana while it is cut.
  EXPECT_PREEDIT("あ", command);
  EXPECT_FALSE(command.output().has_result());
}

// Cover continued physical typing after peeling the Zenz layer.  In live
// conversion mode this must edit the existing reading instead of committing
// the restored Mozc candidate and starting a new composition.
TEST_F(SessionTest, ActualLiveInputZenzRevertThenContinuedTyping) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_use_zenz_live_correction(true);
  config.set_zenz_live_correction_min_key_length(2);
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Conversion\tBackspace\tCancel\n"
      "LiveConversion\tBackspace\tBackspace\n"
      "ZenzConversion\tSpace\tRevertZenzToMozc\n");
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
  SessionTestPeer peer(session);

  Segments first_segments;
  Segment* first = first_segments.add_segment();
  first->set_key("あ");
  AddCandidate("あ", "亜", first);
  Segments second_segments;
  Segment* second = second_segments.add_segment();
  second->set_key("あい");
  AddCandidate("あい", "愛", second);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(2)
      .WillOnce(DoAll(SetArgPointee<1>(first_segments), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(second_segments), Return(true)));

  commands::Command command;
  InsertCharacterString("あい", "ai", &session, &command);
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  ASSERT_TRUE(peer.live_conversion_active_());
  ASSERT_TRUE(command.output().zenz_live_correction_pending());
  Mock::VerifyAndClearExpectations(converter.get());

  ZenzLiveResponse response;
  response.ok = true;
  response.value = "亜衣";
  command.Clear();
  ASSERT_TRUE(peer.ShowZenzLiveFix(response.value, std::vector<size_t>(), &command));
  EXPECT_PREEDIT("亜衣", command);

  ASSERT_TRUE(SendKey("Space", &session, &command));
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  ASSERT_TRUE(peer.live_conversion_active_());
  EXPECT_PREEDIT("愛", command);

  Segments continued_segments;
  Segment* continued = continued_segments.add_segment();
  continued->set_key("あいう");
  AddCandidate("あいう", "愛雨", continued);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(continued_segments), Return(true)));

  // Physical 'u' must extend 'あい' to 'あいう' rather than committing '愛'.
  InsertCharacterString("う", "u", &session, &command);
  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "あいう");
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_TRUE(peer.live_conversion_active_());
  EXPECT_TRUE(command.output().live_conversion());
  EXPECT_FALSE(command.output().has_result());
  // Zenz checks 愛雨 first: the shown 愛 stays and う follows as typed.
  EXPECT_PREEDIT("愛う", command);
}

// Verify user-visible key semantics after the Zenz overlay is removed.  All
// inputs go through Session::SendKey; Zenz network completion alone is mocked.
TEST_F(SessionTest, ActualLiveZenzRevertThenEnterEscapeOrSecondSpace) {
  for (const absl::string_view final_key : {"Enter", "Escape", "Space"}) {
    SCOPED_TRACE(std::string(final_key));
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);
    Session session(engine);
    InitSessionToPrecomposition(&session);

    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(true);
    config.set_live_conversion_min_key_length(2);
    config.set_use_zenz_live_correction(true);
    config.set_zenz_live_correction_min_key_length(2);
    config.set_session_keymap(config::Config::CUSTOM);
    config.set_custom_keymap_table(
        "status\tkey\tcommand\n"
        "Conversion\tSpace\tConvertNext\n"
        "Conversion\tEnter\tCommit\n"
        "Conversion\tEscape\tCancel\n"
        "ZenzConversion\tSpace\tRevertZenzToMozc\n");
    session.SetConfig(config);
    session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
    SessionTestPeer peer(session);

    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key("あい");
    AddCandidate("あい", "愛", segment);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .Times(1)
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

    commands::Command command;
    InsertCharacterString("あい", "ai", &session, &command);
    ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
    ASSERT_TRUE(peer.live_conversion_active_());
    ASSERT_TRUE(command.output().zenz_live_correction_pending());
    Mock::VerifyAndClearExpectations(converter.get());

    ZenzLiveResponse response;
    response.ok = true;
    response.value = "亜衣";
    command.Clear();
    ASSERT_TRUE(peer.ShowZenzLiveFix(response.value, std::vector<size_t>(), &command));
    EXPECT_PREEDIT("亜衣", command);
    ASSERT_TRUE(SendKey("Space", &session, &command));
    ASSERT_TRUE(peer.live_conversion_active_());
    EXPECT_PREEDIT("愛", command);
    EXPECT_FALSE(command.output().has_result());

    ASSERT_TRUE(SendKey(std::string(final_key), &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_FALSE(peer.live_conversion_active_());
    if (final_key == "Enter") {
      EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
      EXPECT_RESULT_AND_KEY("愛", "あい", command);
    } else if (final_key == "Escape") {
      EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
      EXPECT_EQ(session.context().composer().GetQueryForConversion(), "あい");
      EXPECT_PREEDIT("あい", command);
      EXPECT_FALSE(command.output().has_result());
    } else {
      // A second Space is a candidate-navigation request, not a second
      // Zenz-to-Mozc revert.  It deliberately exits live editing mode.
      EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
      EXPECT_FALSE(command.output().has_result());
    }
  }
}

// Replay the actual delayed SessionCommand after a mocked Zenz response has
// already become visible, then after the user physically reverts to Mozc.
// The callback must never replace the user's newer presentation.
TEST_F(SessionTest, ActualLiveStaleZenzCallbackAfterVisibleReplyAndRevert) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(2);
  config.set_use_zenz_live_correction(true);
  config.set_zenz_live_correction_min_key_length(2);
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "ZenzConversion\tSpace\tRevertZenzToMozc\n"
      "Conversion\tEnter\tCommit\n");
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
  SessionTestPeer peer(session);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("あい");
  AddCandidate("あい", "愛", segment);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(1)
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  commands::Command command;
  InsertCharacterString("あい", "ai", &session, &command);
  ASSERT_TRUE(peer.live_conversion_active_());
  ASSERT_TRUE(command.output().zenz_live_correction_pending());
  ASSERT_TRUE(command.output().has_callback());
  const commands::SessionCommand stale_callback =
      command.output().callback().session_command();
  ASSERT_EQ(stale_callback.type(),
            commands::SessionCommand::APPLY_ZENZ_LIVE_CORRECTION);
  Mock::VerifyAndClearExpectations(converter.get());

  ZenzLiveResponse response;
  response.ok = true;
  response.value = "亜衣";
  command.Clear();
  ASSERT_TRUE(peer.ShowZenzLiveFix(response.value, std::vector<size_t>(), &command));
  EXPECT_PREEDIT("亜衣", command);

  // Old Zenz callback after result adoption: preserve the Zenz overlay.
  command.Clear();
  command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
  *command.mutable_input()->mutable_command() = stale_callback;
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_PREEDIT("亜衣", command);

  ASSERT_TRUE(SendKey("Space", &session, &command));
  ASSERT_TRUE(peer.live_conversion_active_());
  EXPECT_PREEDIT("愛", command);

  // The same callback is still stale after the user returned to Mozc.
  command.Clear();
  command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
  *command.mutable_input()->mutable_command() = stale_callback;
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_TRUE(peer.live_conversion_active_());
  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "あい");
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("愛", command);

  ASSERT_TRUE(SendKey("Enter", &session, &command));
  EXPECT_RESULT_AND_KEY("愛", "あい", command);
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);

  // A stale callback must not reopen a committed composition.
  command.Clear();
  command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
  *command.mutable_input()->mutable_command() = stale_callback;
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());
}

// A late response to the previous reading must not override the new reading
// while a subsequent Zenz request is already pending for continued input.
TEST_F(SessionTest, ActualLiveOldZenzCallbackAfterContinuedTyping) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(2);
  config.set_use_zenz_live_correction(true);
  config.set_zenz_live_correction_min_key_length(2);
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "ZenzConversion\tSpace\tRevertZenzToMozc\n");
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
  SessionTestPeer peer(session);

  Segments first_segments;
  Segment* first = first_segments.add_segment();
  first->set_key("あい");
  AddCandidate("あい", "愛", first);
  Segments continued_segments;
  Segment* next = continued_segments.add_segment();
  next->set_key("あいう");
  AddCandidate("あいう", "愛雨", next);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .Times(2)
      .WillOnce(DoAll(SetArgPointee<1>(first_segments), Return(true)))
      .WillOnce(DoAll(SetArgPointee<1>(continued_segments), Return(true)));

  commands::Command command;
  InsertCharacterString("あい", "ai", &session, &command);
  ASSERT_TRUE(command.output().zenz_live_correction_pending());
  ASSERT_TRUE(command.output().has_callback());
  const commands::SessionCommand old_callback =
      command.output().callback().session_command();

  ZenzLiveResponse response;
  response.ok = true;
  response.value = "亜衣";
  command.Clear();
  ASSERT_TRUE(peer.ShowZenzLiveFix(response.value, std::vector<size_t>(), &command));
  ASSERT_TRUE(SendKey("Space", &session, &command));
  ASSERT_TRUE(peer.live_conversion_active_());
  InsertCharacterString("う", "u", &session, &command);
  ASSERT_EQ(session.context().composer().GetQueryForConversion(), "あいう");
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  ASSERT_TRUE(peer.live_conversion_active_());
  ASSERT_TRUE(peer.pending_zenz_live_().pending);
  ASSERT_EQ(peer.pending_zenz_live_().key, "あいう");
  const uint32_t current_generation = peer.pending_zenz_live_().generation;
  ASSERT_NE(old_callback.live_conversion_generation(), current_generation);

  command.Clear();
  command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
  *command.mutable_input()->mutable_command() = old_callback;
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "あいう");
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_TRUE(peer.live_conversion_active_());
  EXPECT_TRUE(peer.pending_zenz_live_().pending);
  EXPECT_EQ(peer.pending_zenz_live_().generation, current_generation);
  EXPECT_EQ(peer.pending_zenz_live_().key, "あいう");
  EXPECT_FALSE(command.output().has_result());
}

TEST_F(SessionTest, InsertAlternateSpaceWithCustomKeyBinding) {
  // This is a unittest against http://b/5872031
  config::Config config;
  constexpr absl::string_view kCustomKeymapTable =
      "status\tkey\tcommand\n"
      "Precomposition\tSpace\tInsertAlternateSpace\n"
      "Precomposition\tShift Space\tInsertAlternateSpace\n";
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(kCustomKeymapTable);
  config.set_space_character_form(config::Config::FUNDAMENTAL_FULL_WIDTH);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
  session.SetConfig(config);
  session.SetKeyMapManager(key_map_manager);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  // A plain space key event dispatched to InsertHalfSpace should be consumed.
  SetUndoContext(&session, converter.get());
  EXPECT_TRUE(TestSendKey("Space", &session, &command));
  EXPECT_FALSE(command.output().consumed());  // should not be consumed.
  // A probe must not invalidate the previously committed text's Undo context.
  EXPECT_TRUE(TryUndoAndAssertSuccess(&session));

  SetUndoContext(&session, converter.get());
  EXPECT_TRUE(SendKey("Space", &session, &command));
  EXPECT_FALSE(command.output().consumed());  // should not be consumed.
  EXPECT_TRUE(TryUndoAndAssertDoNothing(&session));

  // A space key event with any modifier key dispatched to InsertHalfSpace
  // should be consumed.
  SetUndoContext(&session, converter.get());
  EXPECT_TRUE(TestSendKey("Shift Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  // It is OK not to check |TryUndoAndAssertDoNothing| here because this
  // (test) send key event is actually *consumed*.

  EXPECT_TRUE(SendKey("Shift Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_RESULT(" ", command);
  EXPECT_TRUE(TryUndoAndAssertDoNothing(&session));
}

TEST_F(SessionTest, InsertSpaceHalfWidthWithCustomKeyBinding) {
  // This is a unittest against http://b/5872031
  config::Config config;
  constexpr absl::string_view kCustomKeymapTable =
      "status\tkey\tcommand\n"
      "Precomposition\tSpace\tInsertHalfSpace\n"
      "Precomposition\tShift Space\tInsertHalfSpace\n";
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(kCustomKeymapTable);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
  session.SetConfig(config);

  session.SetKeyMapManager(key_map_manager);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  // A plain space key event assigned to InsertHalfSpace should be echoed back.
  SetUndoContext(&session, converter.get());
  EXPECT_TRUE(TestSendKey("Space", &session, &command));
  EXPECT_FALSE(command.output().consumed());  // should not be consumed.
  // A probe must not invalidate the previously committed text's Undo context.
  EXPECT_TRUE(TryUndoAndAssertSuccess(&session));

  SetUndoContext(&session, converter.get());
  EXPECT_TRUE(SendKey("Space", &session, &command));
  EXPECT_FALSE(command.output().consumed());  // should not be consumed.
  EXPECT_TRUE(TryUndoAndAssertDoNothing(&session));

  // A space key event with any modifier key assigned to InsertHalfSpace should
  // be consumed.
  SetUndoContext(&session, converter.get());
  EXPECT_TRUE(TestSendKey("Shift Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  // It is OK not to check |TryUndoAndAssertDoNothing| here because this
  // (test) send key event is actually *consumed*.

  EXPECT_TRUE(SendKey("Shift Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_RESULT(" ", command);
  EXPECT_TRUE(TryUndoAndAssertDoNothing(&session));
}

TEST_F(SessionTest, InsertSpaceFullWidthWithCustomKeyBinding) {
  // This is a unittest against http://b/5872031
  config::Config config;
  constexpr absl::string_view kCustomKeymapTable =
      "status\tkey\tcommand\n"
      "Precomposition\tSpace\tInsertFullSpace\n"
      "Precomposition\tShift Space\tInsertFullSpace\n";
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(kCustomKeymapTable);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
  session.SetConfig(config);
  session.SetKeyMapManager(key_map_manager);
  InitSessionToDirect(&session);

  commands::Command command;

  // A plain space key event assigned to InsertFullSpace should be consumed.
  SetUndoContext(&session, converter.get());
  EXPECT_TRUE(TestSendKey("Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  // It is OK not to check |TryUndoAndAssertDoNothing| here because this
  // (test) send key event is actually *consumed*.

  EXPECT_TRUE(SendKey("Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_RESULT("　", command);  // Full-width space
  EXPECT_TRUE(TryUndoAndAssertDoNothing(&session));

  // A space key event with any modifier key assigned to InsertFullSpace should
  // be consumed.
  SetUndoContext(&session, converter.get());
  EXPECT_TRUE(TestSendKey("Shift Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  // It is OK not to check |TryUndoAndAssertDoNothing| here because this
  // (test) send key event is actually *consumed*.

  EXPECT_TRUE(SendKey("Shift Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_RESULT("　", command);  // Full-width space
  EXPECT_TRUE(TryUndoAndAssertDoNothing(&session));
}

TEST_F(SessionTest, InsertSpaceInDirectMode) {
  config::Config config;
  constexpr absl::string_view kCustomKeymapTable =
      "status\tkey\tcommand\n"
      "Direct\tCtrl a\tInsertSpace\n"
      "Direct\tCtrl b\tInsertAlternateSpace\n"
      "Direct\tCtrl c\tInsertHalfSpace\n"
      "Direct\tCtrl d\tInsertFullSpace\n";
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(kCustomKeymapTable);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
  session.SetConfig(config);
  session.SetKeyMapManager(key_map_manager);
  InitSessionToDirect(&session);

  commands::Command command;

  // [InsertSpace] should be echoes back in the direct mode.
  EXPECT_TRUE(TestSendKey("Ctrl a", &session, &command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_TRUE(SendKey("Ctrl a", &session, &command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());

  // [InsertAlternateSpace] should be echoes back in the direct mode.
  EXPECT_TRUE(TestSendKey("Ctrl b", &session, &command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_TRUE(SendKey("Ctrl b", &session, &command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());

  // [InsertHalfSpace] should be echoes back in the direct mode.
  EXPECT_TRUE(TestSendKey("Ctrl c", &session, &command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_TRUE(SendKey("Ctrl c", &session, &command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());

  // [InsertFullSpace] should be echoes back in the direct mode.
  EXPECT_TRUE(TestSendKey("Ctrl d", &session, &command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_TRUE(SendKey("Ctrl d", &session, &command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());
}

TEST_F(SessionTest, InsertSpaceInCompositionMode) {
  // This is a unittest against http://b/5872031
  config::Config config;
  constexpr absl::string_view kCustomKeymapTable =
      "status\tkey\tcommand\n"
      "Composition\tCtrl a\tInsertSpace\n"
      "Composition\tCtrl b\tInsertAlternateSpace\n"
      "Composition\tCtrl c\tInsertHalfSpace\n"
      "Composition\tCtrl d\tInsertFullSpace\n";
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(kCustomKeymapTable);
  config.set_space_character_form(config::Config::FUNDAMENTAL_FULL_WIDTH);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
  session.SetConfig(config);
  session.SetKeyMapManager(key_map_manager);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  SendKey("a", &session, &command);
  EXPECT_EQ(GetComposition(command), "あ");
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);

  EXPECT_TRUE(TestSendKey("Ctrl a", &session, &command));
  EXPECT_TRUE(command.output().consumed());

  SendKey("Ctrl a", &session, &command);
  EXPECT_EQ(GetComposition(command), "あ　");

  EXPECT_TRUE(TestSendKey("Ctrl b", &session, &command));
  EXPECT_TRUE(command.output().consumed());

  SendKey("Ctrl b", &session, &command);
  EXPECT_EQ(GetComposition(command), "あ　 ");

  EXPECT_TRUE(TestSendKey("Ctrl c", &session, &command));
  EXPECT_TRUE(command.output().consumed());

  SendKey("Ctrl c", &session, &command);
  EXPECT_EQ(GetComposition(command), "あ　  ");

  EXPECT_TRUE(TestSendKey("Ctrl d", &session, &command));
  EXPECT_TRUE(command.output().consumed());

  SendKey("Ctrl d", &session, &command);
  EXPECT_EQ(GetComposition(command), "あ　  　");
}

TEST_F(SessionTest, InsertSpaceInConversionMode) {
  // This is a unittest against http://b/5872031
  config::Config config;
  constexpr absl::string_view kCustomKeymapTable =
      "status\tkey\tcommand\n"
      "Conversion\tCtrl a\tInsertSpace\n"
      "Conversion\tCtrl b\tInsertAlternateSpace\n"
      "Conversion\tCtrl c\tInsertHalfSpace\n"
      "Conversion\tCtrl d\tInsertFullSpace\n";
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(kCustomKeymapTable);
  config.set_space_character_form(config::Config::FUNDAMENTAL_FULL_WIDTH);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
  session.SetConfig(config);
  session.SetKeyMapManager(key_map_manager);

  {
    InitSessionToConversionWithAiueo(&session, converter.get());
    commands::Command command;

    EXPECT_TRUE(TestSendKey("Ctrl a", &session, &command));
    EXPECT_TRUE(command.output().consumed());

    EXPECT_TRUE(SendKey("Ctrl a", &session, &command));
    EXPECT_TRUE(GetComposition(command).empty());
    ASSERT_TRUE(command.output().has_result());
    EXPECT_EQ(command.output().result().value(), "あいうえお　");
    EXPECT_TRUE(TryUndoAndAssertDoNothing(&session));
    Mock::VerifyAndClearExpectations(converter.get());
  }

  {
    InitSessionToConversionWithAiueo(&session, converter.get());
    commands::Command command;

    EXPECT_TRUE(TestSendKey("Ctrl b", &session, &command));
    EXPECT_TRUE(command.output().consumed());

    EXPECT_TRUE(SendKey("Ctrl b", &session, &command));
    EXPECT_TRUE(GetComposition(command).empty());
    ASSERT_TRUE(command.output().has_result());
    EXPECT_EQ(command.output().result().value(), "あいうえお ");
    EXPECT_TRUE(TryUndoAndAssertDoNothing(&session));
    Mock::VerifyAndClearExpectations(converter.get());
  }

  {
    InitSessionToConversionWithAiueo(&session, converter.get());
    commands::Command command;

    EXPECT_TRUE(TestSendKey("Ctrl c", &session, &command));
    EXPECT_TRUE(command.output().consumed());

    EXPECT_TRUE(SendKey("Ctrl c", &session, &command));
    EXPECT_TRUE(GetComposition(command).empty());
    ASSERT_TRUE(command.output().has_result());
    EXPECT_EQ(command.output().result().value(), "あいうえお ");
    EXPECT_TRUE(TryUndoAndAssertDoNothing(&session));
    Mock::VerifyAndClearExpectations(converter.get());
  }

  {
    InitSessionToConversionWithAiueo(&session, converter.get());
    commands::Command command;

    EXPECT_TRUE(TestSendKey("Ctrl d", &session, &command));
    EXPECT_TRUE(command.output().consumed());

    EXPECT_TRUE(SendKey("Ctrl d", &session, &command));
    EXPECT_TRUE(GetComposition(command).empty());
    ASSERT_TRUE(command.output().has_result());
    EXPECT_EQ(command.output().result().value(), "あいうえお　");
    EXPECT_TRUE(TryUndoAndAssertDoNothing(&session));
    Mock::VerifyAndClearExpectations(converter.get());
  }
}

TEST_F(SessionTest, InsertSpaceFullWidthOnHalfKanaInput) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  EXPECT_TRUE(session.CompositionModeHalfKatakana(&command));
  EXPECT_EQ(command.output().mode(), commands::HALF_KATAKANA);
  InsertCharacterChars("a", &session, &command);
  EXPECT_EQ(GetComposition(command), "ｱ");

  command.Clear();
  commands::KeyEvent space_key;
  space_key.set_special_key(commands::KeyEvent::SPACE);
  *command.mutable_input()->mutable_key() = space_key;
  EXPECT_TRUE(session.InsertSpaceFullWidth(&command));
  EXPECT_EQ(GetComposition(command), "ｱ　");  // "ｱ　" (full-width space)
}

TEST_F(SessionTest, IsFullWidthInsertSpace) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  config::Config config;
  commands::Command command;
  const commands::Input empty_input;

  // When |empty_command| does not have |empty_command.key().input()| field,
  // the current input mode will be used.

  {
    // Default config -- follow to the current mode.
    config.set_space_character_form(config::Config::FUNDAMENTAL_INPUT_MODE);
    Session session(engine);
    SessionTestPeer session_peer(session);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);

    // Hiragana
    session.CompositionModeHiragana(&command);
    EXPECT_TRUE(session_peer.IsFullWidthInsertSpace(empty_input));
    // Full-Katakana
    command.Clear();
    session.CompositionModeFullKatakana(&command);
    EXPECT_TRUE(session_peer.IsFullWidthInsertSpace(empty_input));
    // Half-Katakana
    command.Clear();
    session.CompositionModeHalfKatakana(&command);
    EXPECT_FALSE(session_peer.IsFullWidthInsertSpace(empty_input));
    // Full-ASCII
    command.Clear();
    session.CompositionModeFullASCII(&command);
    EXPECT_TRUE(session_peer.IsFullWidthInsertSpace(empty_input));
    // Half-ASCII
    command.Clear();
    session.CompositionModeHalfASCII(&command);
    EXPECT_FALSE(session_peer.IsFullWidthInsertSpace(empty_input));
    // Direct
    command.Clear();
    session.IMEOff(&command);
    EXPECT_FALSE(session_peer.IsFullWidthInsertSpace(empty_input));
  }

  {
    // Set config to 'half' -- all mode has to emit half-width space.
    config.set_space_character_form(config::Config::FUNDAMENTAL_HALF_WIDTH);
    Session session(engine);
    SessionTestPeer session_peer(session);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);

    // Hiragana
    command.Clear();
    session.CompositionModeHiragana(&command);
    EXPECT_FALSE(session_peer.IsFullWidthInsertSpace(empty_input));
    // Full-Katakana
    command.Clear();
    session.CompositionModeFullKatakana(&command);
    EXPECT_FALSE(session_peer.IsFullWidthInsertSpace(empty_input));
    // Half-Katakana
    command.Clear();
    session.CompositionModeHalfKatakana(&command);
    EXPECT_FALSE(session_peer.IsFullWidthInsertSpace(empty_input));
    // Full-ASCII
    command.Clear();
    session.CompositionModeFullASCII(&command);
    EXPECT_FALSE(session_peer.IsFullWidthInsertSpace(empty_input));
    // Half-ASCII
    command.Clear();
    session.CompositionModeHalfASCII(&command);
    EXPECT_FALSE(session_peer.IsFullWidthInsertSpace(empty_input));
    // Direct
    command.Clear();
    session.IMEOff(&command);
    EXPECT_FALSE(session_peer.IsFullWidthInsertSpace(empty_input));
  }

  {
    // Set config to 'FULL' -- all mode except for DIRECT emits
    // full-width space.
    config.set_space_character_form(config::Config::FUNDAMENTAL_FULL_WIDTH);
    Session session(engine);
    SessionTestPeer session_peer(session);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);

    // Hiragana
    command.Clear();
    session.CompositionModeHiragana(&command);
    EXPECT_TRUE(session_peer.IsFullWidthInsertSpace(empty_input));
    // Full-Katakana
    command.Clear();
    session.CompositionModeFullKatakana(&command);
    EXPECT_TRUE(session_peer.IsFullWidthInsertSpace(command.input()));
    // Half-Katakana
    command.Clear();
    session.CompositionModeHalfKatakana(&command);
    EXPECT_TRUE(session_peer.IsFullWidthInsertSpace(empty_input));
    // Full-ASCII
    command.Clear();
    session.CompositionModeFullASCII(&command);
    EXPECT_TRUE(session_peer.IsFullWidthInsertSpace(empty_input));
    // Half-ASCII
    command.Clear();
    session.CompositionModeHalfASCII(&command);
    EXPECT_TRUE(session_peer.IsFullWidthInsertSpace(empty_input));
    // Direct
    command.Clear();
    session.IMEOff(&command);
    EXPECT_FALSE(session_peer.IsFullWidthInsertSpace(empty_input));
  }

  // When |input| has |input.key().mode()| field,
  // the specified input mode by |input| will be used.

  {
    // Default config -- follow to the current mode.
    config.set_space_character_form(config::Config::FUNDAMENTAL_INPUT_MODE);
    Session session(engine);
    SessionTestPeer session_peer(session);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);

    // Use HALF_KATAKANA for the new input mode
    commands::Input input;
    input.mutable_key()->set_mode(commands::HALF_KATAKANA);

    // Hiragana
    commands::Command command;
    session.CompositionModeHiragana(&command);
    EXPECT_FALSE(session_peer.IsFullWidthInsertSpace(input));
    // Full-Katakana
    command.Clear();
    session.CompositionModeFullKatakana(&command);
    EXPECT_FALSE(session_peer.IsFullWidthInsertSpace(input));
    // Half-Katakana
    command.Clear();
    session.CompositionModeHalfKatakana(&command);
    EXPECT_FALSE(session_peer.IsFullWidthInsertSpace(input));
    // Full-ASCII
    command.Clear();
    session.CompositionModeFullASCII(&command);
    EXPECT_FALSE(session_peer.IsFullWidthInsertSpace(input));
    // Half-ASCII
    command.Clear();
    session.CompositionModeHalfASCII(&command);
    EXPECT_FALSE(session_peer.IsFullWidthInsertSpace(input));
    // Direct
    command.Clear();
    session.IMEOff(&command);
    EXPECT_FALSE(session_peer.IsFullWidthInsertSpace(input));

    // Use FULL_ASCII for the new input mode
    input.mutable_key()->set_mode(commands::FULL_ASCII);

    // Hiragana
    command.Clear();
    session.CompositionModeHiragana(&command);
    EXPECT_TRUE(session_peer.IsFullWidthInsertSpace(input));
    // Full-Katakana
    command.Clear();
    session.CompositionModeFullKatakana(&command);
    EXPECT_TRUE(session_peer.IsFullWidthInsertSpace(input));
    // Half-Katakana
    command.Clear();
    session.CompositionModeHalfKatakana(&command);
    EXPECT_TRUE(session_peer.IsFullWidthInsertSpace(input));
    // Full-ASCII
    command.Clear();
    session.CompositionModeFullASCII(&command);
    EXPECT_TRUE(session_peer.IsFullWidthInsertSpace(input));
    // Half-ASCII
    command.Clear();
    session.CompositionModeHalfASCII(&command);
    EXPECT_TRUE(session_peer.IsFullWidthInsertSpace(input));
    // Direct
    command.Clear();
    session.IMEOff(&command);
    EXPECT_FALSE(session_peer.IsFullWidthInsertSpace(input));
  }
}

TEST_F(SessionTest, Issue1951385) {
  // This is a unittest against http://b/1951385

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  const std::string exceeded_preedit(500, 'a');
  ASSERT_EQ(exceeded_preedit.size(), 500);
  InsertCharacterChars(exceeded_preedit, &session, &command);

  Segments segments;
  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(false)));

  command.Clear();
  session.ConvertToFullASCII(&command);
  EXPECT_FALSE(command.output().has_candidate_window());

  // The status should remain the preedit status, although the
  // previous command was convert.  The next command makes sure that
  // the preedit will disappear by canceling the preedit status.
  command.Clear();
  command.mutable_input()->mutable_key()->set_special_key(
      commands::KeyEvent::ESCAPE);
  EXPECT_FALSE(command.output().has_preedit());
}

TEST_F(SessionTest, Issue1978201) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  // This is a unittest against http://b/1978201
  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("いんぼう");
  segment->add_candidate()->value = "陰謀";
  segment->add_candidate()->value = "陰謀論";
  segment->add_candidate()->value = "陰謀説";

  commands::Command command;
  EXPECT_TRUE(session.SegmentWidthShrink(&command));

  command.Clear();
  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_TRUE(session.Convert(&command));

  command.Clear();
  EXPECT_TRUE(session.CommitSegment(&command));
  EXPECT_RESULT("陰謀", command);
  EXPECT_FALSE(command.output().has_preedit());
}

TEST_F(SessionTest, Issue1975771) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  // This is a unittest against http://b/1975771
  Session session(engine);
  InitSessionToPrecomposition(&session);

  // Trigger suggest by pressing "a".
  Segments segments;
  SetAiueo(&segments);
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  commands::Command command;
  commands::KeyEvent* key_event = command.mutable_input()->mutable_key();
  key_event->set_key_code('a');
  key_event->set_modifiers(0);  // No modifiers.
  EXPECT_TRUE(session.InsertCharacter(&command));

  // Click the first candidate.
  EXPECT_CALL(*converter, PrependCandidates(_, _, _))
      .WillRepeatedly(SetArgPointee<2>(segments));
  SetSendCommandCommand(commands::SessionCommand::SELECT_CANDIDATE, &command);
  command.mutable_input()->mutable_command()->set_id(0);
  EXPECT_TRUE(session.SendCommand(&command));

  // After select candidate session.status_ should be
  // SessionStatus::CONVERSION.

  // ↓ moves among the predictions (Space would open the conversion
  // candidates of the prediction chosen).
  SendSpecialKey(commands::KeyEvent::DOWN, &session, &command);
  EXPECT_TRUE(command.output().has_candidate_window());
  // The second candidate should be selected.
  EXPECT_EQ(command.output().candidate_window().focused_index(), 1);
}

TEST_F(SessionTest, Issue2029466) {
  // This is a unittest against http://b/2029466
  //
  // "a<tab><ctrl-N>a" raised an exception because CommitFirstSegment
  // did not check if the current status is in conversion or
  // precomposition.

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("a", &session, &command);

  // <tab>
  Segments segments;
  SetAiueo(&segments);
  EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .WillOnce(DoAll(SetArgPointee<2>(segments), Return(true)));
  command.Clear();
  EXPECT_TRUE(session.PredictAndConvert(&command));

  // <ctrl-N>
  segments.Clear();
  // FinishConversion is expected to return empty Segments.
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(SetArgPointee<1>(segments));
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(false)));
  command.Clear();
  EXPECT_TRUE(session.CommitSegment(&command));

  InsertCharacterChars("a", &session, &command);
  EXPECT_SINGLE_SEGMENT("あ", command);
  EXPECT_FALSE(command.output().has_candidate_window());
}

TEST_F(SessionTest, Issue2034943) {
  // This is a unittest against http://b/2029466
  //
  // The composition should have been reset if CommitSegment submitted
  // the all segments (e.g. the size of segments is one).

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  InsertCharacterChars("mozu", &session, &command);

  {  // Initialize a suggest result triggered by "mozu".
    Segments segments;
    Segment* segment = segments.add_segment();
    segment->set_key("mozu");
    converter::Candidate* candidate;
    candidate = segment->add_candidate();
    candidate->value = "MOZU";
    const ConversionRequest request = CreateConversionRequest(session);
    FillT13Ns(request, &segments);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  }
  // Get conversion
  command.Clear();
  EXPECT_TRUE(session.Convert(&command));

  // submit segment
  command.Clear();
  EXPECT_TRUE(session.CommitSegment(&command));

  // The composition should have been reset.
  InsertCharacterChars("ku", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "く");
}

TEST_F(SessionTest, Issue2026354) {
  // This is a unittest against http://b/2026354

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);

  // Trigger suggest by pressing "a".
  Segments segments;
  SetAiueo(&segments);
  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  EXPECT_TRUE(session.Convert(&command));

  //  EXPECT_TRUE(session.ConvertNext(&command));
  TestSendKey("Space", &session, &command);
  EXPECT_PREEDIT("あいうえお", command);
  command.mutable_output()->clear_candidate_window();
  EXPECT_FALSE(command.output().has_candidate_window());
}

TEST_F(SessionTest, Issue2066906) {
  // This is a unittest against http://b/2066906

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("a");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->value = "abc";
  candidate = segment->add_candidate();
  candidate->value = "abcdef";
  EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .WillRepeatedly(DoAll(SetArgPointee<2>(segments), Return(true)));

  // Prediction with "a"
  commands::Command command;
  EXPECT_TRUE(session.PredictAndConvert(&command));
  EXPECT_FALSE(command.output().has_result());

  // Commit
  command.Clear();
  EXPECT_TRUE(session.Commit(&command));
  EXPECT_RESULT("abc", command);

  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  InsertCharacterChars("a", &session, &command);
  EXPECT_FALSE(command.output().has_result());
}

TEST_F(SessionTest, Issue2187132) {
  // This is a unittest against http://b/2187132

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  // Shift + Ascii triggers temporary input mode switch.
  SendKey("A", &session, &command);
  SendKey("Enter", &session, &command);

  // After submission, input mode should be reverted.
  SendKey("a", &session, &command);
  EXPECT_EQ(GetComposition(command), "あ");

  command.Clear();
  session.EditCancel(&command);
  EXPECT_TRUE(GetComposition(command).empty());

  // If a user intentionally switched an input mode, it should remain.
  EXPECT_TRUE(session.CompositionModeHalfASCII(&command));
  SendKey("A", &session, &command);
  SendKey("Enter", &session, &command);
  SendKey("a", &session, &command);
  EXPECT_EQ(GetComposition(command), "a");
}

TEST_F(SessionTest, Issue2190364) {
  // This is a unittest against http://b/2190364
  config::Config config;
  config.set_preedit_method(config::Config::KANA);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  session.SetConfig(config);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  session.ToggleAlphanumericMode(&command);

  InsertCharacterCodeAndString('a', "ち", &session, &command);
  EXPECT_EQ(GetComposition(command), "a");

  command.Clear();
  session.ToggleAlphanumericMode(&command);
  EXPECT_EQ(GetComposition(command), "a");

  InsertCharacterCodeAndString('i', "に", &session, &command);
  EXPECT_EQ(GetComposition(command), "aに");
}

TEST_F(SessionTest, Issue1556649) {
  // This is a unittest against http://b/1556649

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  InsertCharacterChars("kudoudesu", &session, &command);
  EXPECT_EQ(GetComposition(command), "くどうです");
  EXPECT_EQ(command.output().preedit().cursor(), 5);

  command.Clear();
  EXPECT_TRUE(session.DisplayAsHalfKatakana(&command));
  EXPECT_EQ(GetComposition(command), "ｸﾄﾞｳﾃﾞｽ");
  EXPECT_EQ(command.output().preedit().cursor(), 7);

  for (size_t i = 0; i < 7; ++i) {
    const size_t expected_pos = 6 - i;
    EXPECT_TRUE(SendKey("Left", &session, &command));
    EXPECT_EQ(command.output().preedit().cursor(), expected_pos);
  }
}

TEST_F(SessionTest, Issue1518994) {
  // This is a unittest against http://b/1518994.

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  // - Can't input space in ascii mode.
  {
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;
    EXPECT_TRUE(SendKey("a", &session, &command));
    command.Clear();
    EXPECT_TRUE(session.ToggleAlphanumericMode(&command));
    EXPECT_TRUE(SendKey("i", &session, &command));
    EXPECT_EQ(GetComposition(command), "あi");

    EXPECT_TRUE(SendKey("Space", &session, &command));
    EXPECT_EQ(GetComposition(command), "あi ");
  }

  {
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;
    EXPECT_TRUE(SendKey("a", &session, &command));
    EXPECT_TRUE(SendKey("I", &session, &command));
    EXPECT_EQ(GetComposition(command), "あI");

    EXPECT_TRUE(SendKey("Space", &session, &command));
    EXPECT_EQ(GetComposition(command), "あI ");
  }
}

TEST_F(SessionTest, Issue1571043) {
  // This is a unittest against http://b/1571043.
  // - Underline of composition is separated.

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  InsertCharacterChars("aiu", &session, &command);
  EXPECT_EQ(GetComposition(command), "あいう");

  for (size_t i = 0; i < 3; ++i) {
    const size_t expected_pos = 2 - i;
    EXPECT_TRUE(SendKey("Left", &session, &command));
    EXPECT_EQ(command.output().preedit().cursor(), expected_pos);
    EXPECT_EQ(command.output().preedit().segment_size(), 1);
  }
}

TEST_F(SessionTest, Issue2217250) {
  // This is a unittest against http://b/2217250.
  // Temporary direct input mode through a special sequence such as
  // www. continues even after committing them

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  InsertCharacterChars("www.", &session, &command);
  EXPECT_EQ(GetComposition(command), "www.");
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

  SendKey("Enter", &session, &command);
  EXPECT_EQ(command.output().result().value(), "www.");
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
}

TEST_F(SessionTest, Issue2223823) {
  // This is a unittest against http://b/2223823
  // Input mode does not recover like MS-IME by single shift key down
  // and up.

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  SendKey("G", &session, &command);
  EXPECT_EQ(GetComposition(command), "G");
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

  SendKey("Shift", &session, &command);
  EXPECT_EQ(GetComposition(command), "G");
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
}

TEST_F(SessionTest, Issue2223762) {
  // This tests the Windows MS-IME Space binding on all platforms.
  // KOTOERI uses InsertSpace instead of ReconvertSelectionOrInsertSpace.
  config::Config config;
  config.set_session_keymap(config::Config::MSIME);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
  InitSessionToPrecomposition(&session);
  commands::Command command;

  EXPECT_TRUE(session.CompositionModeHalfASCII(&command));
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

  EXPECT_TRUE(TestSendKey("Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_TRUE(SendKey("Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_RESULT(" ", command);
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);
}

TEST_F(SessionTest, Issue2223755) {
  // This is a unittest against http://b/2223755.
  // - F6 and F7 convert space to half-width.

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  {  // DisplayAsFullKatakana
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;

    EXPECT_TRUE(SendKey("a", &session, &command));
    EXPECT_TRUE(SendKey("Eisu", &session, &command));
    EXPECT_TRUE(SendKey("Space", &session, &command));
    EXPECT_TRUE(SendKey("Eisu", &session, &command));
    EXPECT_TRUE(SendKey("i", &session, &command));

    EXPECT_EQ(GetComposition(command), "あ い");

    command.Clear();
    EXPECT_TRUE(session.DisplayAsFullKatakana(&command));

    EXPECT_EQ(GetComposition(command), "ア　イ");  // fullwidth space
  }

  {  // ConvertToFullKatakana
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;

    EXPECT_TRUE(SendKey("a", &session, &command));
    EXPECT_TRUE(SendKey("Eisu", &session, &command));
    EXPECT_TRUE(SendKey("Space", &session, &command));
    EXPECT_TRUE(SendKey("Eisu", &session, &command));
    EXPECT_TRUE(SendKey("i", &session, &command));

    EXPECT_EQ(GetComposition(command), "あ い");

    {  // Initialize the mock converter to generate t13n candidates.
      Segments segments;
      Segment* segment;
      segment = segments.add_segment();
      segment->set_key("あ い");
      converter::Candidate* candidate;
      candidate = segment->add_candidate();
      candidate->value = "あ い";
      const ConversionRequest request = CreateConversionRequest(session);
      FillT13Ns(request, &segments);
      EXPECT_CALL(*converter, StartConversion(_, _))
          .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    }

    command.Clear();
    EXPECT_TRUE(session.ConvertToFullKatakana(&command));

    EXPECT_EQ(GetComposition(command), "ア　イ");  // fullwidth space
  }
}

TEST_F(SessionTest, ImeOnFromShiftAsciiInvalidatesOldSuggestions) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_dictionary_suggest(true);
  config.set_shift_key_mode_switch(config::Config::ASCII_INPUT_MODE);
  config.set_session_keymap(config::Config::MSIME);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));

  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillRepeatedly(Invoke([](const ConversionRequest& request,
                                Segments* output) {
        output->InitForConvert(request.key());
        AddCandidate(request.key(), request.composer().GetRawString(),
                     output->mutable_conversion_segment(0));
        return true;
      }));

  commands::Command command;
  ASSERT_TRUE(SendKey("A", &session, &command));
  ASSERT_TRUE(SendKey("I", &session, &command));
  EXPECT_EQ(session.context().composer().GetRawString(), "AI");
  ASSERT_TRUE(command.output().has_candidate_window());

  command.Clear();
  ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::ON, &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_FALSE(command.output().has_candidate_window());
  EXPECT_TRUE(session.context().composer().suppress_language_aware_raw_input());
  EXPECT_EQ(session.context().composer().GetInputMode(),
            transliteration::HIRAGANA);
  EXPECT_EQ(session.context().composer().GetRawString(), "AI");

  command.Clear();
  ASSERT_TRUE(SendKey("d", &session, &command));
  ASSERT_TRUE(SendKey("e", &session, &command));
  EXPECT_TRUE(session.context().composer().suppress_language_aware_raw_input());
}

TEST_F(SessionTest, SwitchToHiraganaCommandClearsAsciiSuggestion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_dictionary_suggest(true);
  config.set_shift_key_mode_switch(config::Config::ASCII_INPUT_MODE);
  session.SetConfig(config);

  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillRepeatedly(Invoke([](const ConversionRequest& request,
                                Segments* output) {
        output->InitForConvert(request.key());
        AddCandidate(request.key(), request.composer().GetRawString(),
                     output->mutable_conversion_segment(0));
        return true;
      }));

  commands::Command command;
  ASSERT_TRUE(SendKey("A", &session, &command));
  ASSERT_TRUE(SendKey("I", &session, &command));
  ASSERT_TRUE(command.output().has_candidate_window());

  command.Clear();
  SetSendCommandCommand(commands::SessionCommand::SWITCH_COMPOSITION_MODE,
                        &command);
  command.mutable_input()->mutable_command()->set_composition_mode(
      commands::HIRAGANA);
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_FALSE(command.output().has_candidate_window());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_TRUE(session.context().composer().suppress_language_aware_raw_input());
  EXPECT_EQ(session.context().composer().GetRawString(), "AI");
}

TEST_F(SessionTest, ImeOnRestoresShiftAsciiWithoutCommittingPreedit) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_session_keymap(config::Config::MSIME);
  config.set_shift_key_mode_switch(config::Config::ASCII_INPUT_MODE);
  config.set_use_live_conversion(false);
  config.set_use_dictionary_suggest(false);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));

  commands::Command command;
  ASSERT_TRUE(SendKey("G", &session, &command));
  ASSERT_TRUE(SendKey("o", &session, &command));
  ASSERT_TRUE(SendKey("o", &session, &command));
  ASSERT_EQ(session.context().state(), ImeContext::COMPOSITION);
  ASSERT_EQ(session.context().composer().GetInputMode(),
            transliteration::HALF_ASCII);
  ASSERT_EQ(session.context().composer().GetComebackInputMode(),
            transliteration::HIRAGANA);
  EXPECT_PREEDIT("Goo", command);

  ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::ON, &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  EXPECT_PREEDIT("Goo", command);
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
  ASSERT_TRUE(command.output().has_status());
  EXPECT_TRUE(command.output().status().activated());
  EXPECT_EQ(command.output().status().mode(), commands::HIRAGANA);
  EXPECT_EQ(command.output().status().comeback_mode(), commands::HIRAGANA);

  ASSERT_TRUE(SendKey("a", &session, &command));
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("Gooあ", command);
}

TEST_F(SessionTest, ImeOnRestoresHiraganaFromShiftAsciiAfterKatakana) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_session_keymap(config::Config::MSIME);
  config.set_shift_key_mode_switch(config::Config::ASCII_INPUT_MODE);
  config.set_use_live_conversion(false);
  config.set_use_dictionary_suggest(false);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));

  commands::Command command;
  ASSERT_TRUE(session.CompositionModeFullKatakana(&command));
  ASSERT_TRUE(SendKey("G", &session, &command));
  ASSERT_EQ(session.context().composer().GetInputMode(),
            transliteration::HALF_ASCII);
  ASSERT_EQ(session.context().composer().GetComebackInputMode(),
            transliteration::FULL_KATAKANA);

  ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::ON, &session, &command));
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("G", command);
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
  EXPECT_EQ(command.output().status().comeback_mode(), commands::HIRAGANA);
}

TEST_F(SessionTest, ImeOnKeepsExplicitHalfAsciiModeAndPreedit) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_session_keymap(config::Config::MSIME);
  config.set_use_live_conversion(false);
  config.set_use_dictionary_suggest(false);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));

  commands::Command command;
  ASSERT_TRUE(session.CompositionModeHalfASCII(&command));
  ASSERT_TRUE(SendKey("a", &session, &command));
  EXPECT_PREEDIT("a", command);
  ASSERT_EQ(session.context().composer().GetComebackInputMode(),
            transliteration::HALF_ASCII);

  ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::ON, &session, &command));
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("a", command);
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);
  EXPECT_EQ(command.output().status().mode(), commands::HALF_ASCII);
}

TEST_F(SessionTest, ImeOnDoesNotCommitExistingHiraganaPreedit) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_session_keymap(config::Config::MSIME);
  config.set_use_live_conversion(false);
  config.set_use_dictionary_suggest(false);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));

  commands::Command command;
  ASSERT_TRUE(SendKey("a", &session, &command));
  EXPECT_PREEDIT("あ", command);
  ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::ON, &session, &command));
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("あ", command);
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
}

TEST_F(SessionTest, Issue2269058) {
  // This is a unittest against http://b/2269058.
  // - Temporary input mode should not be overridden by a permanent
  //   input mode change.

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  EXPECT_TRUE(SendKey("G", &session, &command));
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

  command.Clear();
  EXPECT_TRUE(session.CompositionModeHalfASCII(&command));
  EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

  EXPECT_TRUE(SendKey("Shift", &session, &command));
  EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
}

TEST_F(SessionTest, Issue2272745) {
  // This is a unittest against http://b/2272745.
  // A temporary input mode remains when a composition is canceled.

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  {
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;

    EXPECT_TRUE(SendKey("G", &session, &command));
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

    EXPECT_TRUE(SendKey("Backspace", &session, &command));
    EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
  }

  {
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;

    EXPECT_TRUE(SendKey("G", &session, &command));
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

    EXPECT_TRUE(SendKey("Escape", &session, &command));
    EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
  }
}

TEST_F(SessionTest, Issue2282319) {
  // This is a unittest against http://b/2282319.
  // InsertFullSpace is not working in half-width input mode.
  config::Config config;
  config.set_session_keymap(config::Config::MSIME);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
  InitSessionToPrecomposition(&session);
  session.SetConfig(config);
  session.SetKeyMapManager(key_map_manager);

  commands::Command command;
  EXPECT_TRUE(session.CompositionModeHalfASCII(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().mode(), mozc::commands::HALF_ASCII);

  EXPECT_TRUE(TestSendKey("a", &session, &command));
  EXPECT_TRUE(command.output().consumed());

  EXPECT_TRUE(SendKey("a", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_PREEDIT("a", command);

  EXPECT_TRUE(TestSendKey("Ctrl Shift Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());

  EXPECT_TRUE(SendKey("Ctrl Shift Space", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_PREEDIT("a　", command);  // Full-width space
}

TEST_F(SessionTest, Issue2297060) {
  // This is a unittest against http://b/2297060.
  // Ctrl-Space is not working
  config::Config config;
  config.set_session_keymap(config::Config::MSIME);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
  InitSessionToPrecomposition(&session);
  session.SetConfig(config);
  session.SetKeyMapManager(key_map_manager);

  commands::Command command;
  EXPECT_TRUE(SendKey("Ctrl Space", &session, &command));
  EXPECT_FALSE(command.output().consumed());
}

TEST_F(SessionTest, Issue2379374) {
  // This is a unittest against http://b/2379374.
  // Numpad ignores Direct input style when typing after conversion.

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  // Set numpad_character_form with NUMPAD_DIRECT_INPUT
  config::Config config;
  config.set_numpad_character_form(config::Config::NUMPAD_DIRECT_INPUT);
  session.SetConfig(config);

  Segments segments;
  {  // Set mock conversion.
    Segment* segment;
    converter::Candidate* candidate;

    segment = segments.add_segment();
    segment->set_key("あ");
    candidate = segment->add_candidate();
    candidate->value = "亜";
    const ConversionRequest request = CreateConversionRequest(session);
    FillT13Ns(request, &segments);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  }

  EXPECT_TRUE(SendKey("a", &session, &command));
  EXPECT_EQ(GetComposition(command), "あ");

  EXPECT_TRUE(SendKey("Space", &session, &command));
  EXPECT_EQ(GetComposition(command), "亜");

  EXPECT_TRUE(SendKey("Numpad0", &session, &command));
  EXPECT_TRUE(GetComposition(command).empty());
  EXPECT_RESULT_AND_KEY("亜0", "あ0", command);

  // The previous Numpad0 must not affect the current composition.
  EXPECT_TRUE(SendKey("a", &session, &command));
  EXPECT_EQ(GetComposition(command), "あ");
}

TEST_F(SessionTest, Issue2569789) {
  // This is a unittest against http://b/2379374.
  // After typing "google", the input mode does not come back to the
  // previous input mode.

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  {
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;

    InsertCharacterChars("google", &session, &command);
    EXPECT_EQ(GetComposition(command), "google");
    EXPECT_EQ(command.output().mode(), commands::HIRAGANA);

    EXPECT_TRUE(SendKey("enter", &session, &command));
    ASSERT_TRUE(command.output().has_result());
    EXPECT_EQ(command.output().result().value(), "google");
    EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
  }

  {
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;

    InsertCharacterChars("Google", &session, &command);
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

    EXPECT_TRUE(SendKey("enter", &session, &command));
    ASSERT_TRUE(command.output().has_result());
    EXPECT_EQ(command.output().result().value(), "Google");
    EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
  }

  {
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;

    InsertCharacterChars("Google", &session, &command);
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

    EXPECT_TRUE(SendKey("shift", &session, &command));
    EXPECT_EQ(GetComposition(command), "Google");
    EXPECT_EQ(command.output().mode(), commands::HIRAGANA);

    InsertCharacterChars("aaa", &session, &command);
    EXPECT_EQ(GetComposition(command), "Googleあああ");
  }

  {
    Session session(engine);
    InitSessionToPrecomposition(&session);
    commands::Command command;

    InsertCharacterChars("http", &session, &command);
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);

    EXPECT_TRUE(SendKey("enter", &session, &command));
    ASSERT_TRUE(command.output().has_result());
    EXPECT_EQ(command.output().result().value(), "http");
    EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
  }
}

TEST_F(SessionTest, Issue2555503) {
  // This is a unittest against http://b/2555503.
  // Mode respects the previous character too much.

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  SendKey("a", &session, &command);

  command.Clear();
  session.CompositionModeFullKatakana(&command);

  SendKey("i", &session, &command);
  EXPECT_EQ(GetComposition(command), "あイ");

  SendKey("backspace", &session, &command);
  EXPECT_EQ(GetComposition(command), "あ");
  EXPECT_EQ(command.output().mode(), commands::FULL_KATAKANA);
}

TEST_F(SessionTest, Issue2791640) {
  // This is a unittest against http://b/2791640.
  // Existing preedit should be committed when IME is turned off.

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  SendKey("a", &session, &command);
  SendKey("hankaku/zenkaku", &session, &command);

  ASSERT_TRUE(command.output().consumed());

  ASSERT_TRUE(command.output().has_result());
  EXPECT_EQ(command.output().result().value(), "あ");
  EXPECT_EQ(command.output().mode(), commands::DIRECT);

  ASSERT_FALSE(command.output().has_preedit());
}

TEST_F(SessionTest, CommitExistingPreeditWhenIMEIsTurnedOff) {
  // Existing preedit should be committed when IME is turned off.

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  // Check "hankaku/zenkaku"
  {
    Session session(engine);
    InitSessionToPrecomposition(&session);

    commands::Command command;
    SendKey("a", &session, &command);
    SendKey("hankaku/zenkaku", &session, &command);

    ASSERT_TRUE(command.output().consumed());

    ASSERT_TRUE(command.output().has_result());
    EXPECT_EQ(command.output().result().value(), "あ");
    EXPECT_EQ(command.output().mode(), commands::DIRECT);

    ASSERT_FALSE(command.output().has_preedit());
  }

  // Check "kanji"
  {
    Session session(engine);
    InitSessionToPrecomposition(&session);

    commands::Command command;
    SendKey("a", &session, &command);
    SendKey("kanji", &session, &command);

    ASSERT_TRUE(command.output().consumed());

    ASSERT_TRUE(command.output().has_result());
    EXPECT_EQ(command.output().result().value(), "あ");
    EXPECT_EQ(command.output().mode(), commands::DIRECT);

    ASSERT_FALSE(command.output().has_preedit());
  }
}

TEST_F(SessionTest, SendKeyDirectInputStateTest) {
  // InputModeChange commands from direct mode are supported only for Windows
  // for now.
}

TEST_F(SessionTest, HandlingDirectInputTableAttribute) {
  auto table = std::make_shared<composer::Table>();
  table->AddRuleWithAttributes("ka", "か", "", composer::DIRECT_INPUT);
  table->AddRuleWithAttributes("tt", "っ", "t", composer::DIRECT_INPUT);
  table->AddRuleWithAttributes("ta", "た", "", composer::NO_TABLE_ATTRIBUTE);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  session.get_internal_composer_only_for_unittest()->SetTable(table);

  commands::Command command;
  SendKey("k", &session, &command);
  EXPECT_FALSE(command.output().has_result());

  SendKey("a", &session, &command);
  EXPECT_RESULT("か", command);

  SendKey("t", &session, &command);
  EXPECT_FALSE(command.output().has_result());

  SendKey("t", &session, &command);
  EXPECT_FALSE(command.output().has_result());

  SendKey("a", &session, &command);
  EXPECT_RESULT("った", command);
}

TEST_F(SessionTest, IMEOnWithModeTest) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  {
    Session session(engine);
    InitSessionToDirect(&session);

    commands::Command command;
    command.mutable_input()->mutable_key()->set_mode(commands::HIRAGANA);
    EXPECT_TRUE(session.IMEOn(&command));
    EXPECT_TRUE(command.output().has_consumed());
    EXPECT_TRUE(command.output().consumed());
    EXPECT_TRUE(command.output().has_mode());
    EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
    SendKey("a", &session, &command);
    EXPECT_SINGLE_SEGMENT("あ", command);
  }
  {
    Session session(engine);
    InitSessionToDirect(&session);

    commands::Command command;
    command.mutable_input()->mutable_key()->set_mode(commands::FULL_KATAKANA);
    EXPECT_TRUE(session.IMEOn(&command));
    EXPECT_TRUE(command.output().has_mode());
    EXPECT_EQ(command.output().mode(), commands::FULL_KATAKANA);
    SendKey("a", &session, &command);
    EXPECT_SINGLE_SEGMENT("ア", command);
  }
  {
    Session session(engine);
    InitSessionToDirect(&session);

    commands::Command command;
    command.mutable_input()->mutable_key()->set_mode(commands::HALF_KATAKANA);
    EXPECT_TRUE(session.IMEOn(&command));
    EXPECT_TRUE(command.output().has_mode());
    EXPECT_EQ(command.output().mode(), commands::HALF_KATAKANA);
    SendKey("a", &session, &command);
    // "ｱ" (half-width Katakana)
    EXPECT_SINGLE_SEGMENT("ｱ", command);
  }
  {
    Session session(engine);
    InitSessionToDirect(&session);

    commands::Command command;
    command.mutable_input()->mutable_key()->set_mode(commands::FULL_ASCII);
    EXPECT_TRUE(session.IMEOn(&command));
    EXPECT_TRUE(command.output().has_mode());
    EXPECT_EQ(command.output().mode(), commands::FULL_ASCII);
    SendKey("a", &session, &command);
    EXPECT_SINGLE_SEGMENT("ａ", command);
  }
  {
    Session session(engine);
    InitSessionToDirect(&session);

    commands::Command command;
    command.mutable_input()->mutable_key()->set_mode(commands::HALF_ASCII);
    EXPECT_TRUE(session.IMEOn(&command));
    EXPECT_TRUE(command.output().has_mode());
    EXPECT_EQ(command.output().mode(), commands::HALF_ASCII);
    SendKey("a", &session, &command);
    EXPECT_SINGLE_SEGMENT("a", command);
  }
}

TEST_F(SessionTest, CompositionModeConsumed) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  EXPECT_TRUE(session.CompositionModeHiragana(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().mode(), mozc::commands::HIRAGANA);
  command.Clear();
  EXPECT_TRUE(session.CompositionModeFullKatakana(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().mode(), mozc::commands::FULL_KATAKANA);
  command.Clear();
  EXPECT_TRUE(session.CompositionModeHalfKatakana(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().mode(), mozc::commands::HALF_KATAKANA);
  command.Clear();
  EXPECT_TRUE(session.CompositionModeFullASCII(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().mode(), mozc::commands::FULL_ASCII);
  command.Clear();
  EXPECT_TRUE(session.CompositionModeHalfASCII(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().mode(), mozc::commands::HALF_ASCII);
}

TEST_F(SessionTest, InputModeConsumedForTestSendKey) {
  // This test is only for Windows, because InputModeHiragana bound
  // with Hiragana key is only supported on Windows yet.
}

TEST_F(SessionTest, CompositionModeOutputHasComposition) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  SendKey("a", &session, &command);
  EXPECT_SINGLE_SEGMENT("あ", command);

  command.Clear();
  EXPECT_TRUE(session.CompositionModeHiragana(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().mode(), mozc::commands::HIRAGANA);
  EXPECT_SINGLE_SEGMENT("あ", command);

  command.Clear();
  EXPECT_TRUE(session.CompositionModeFullKatakana(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().mode(), mozc::commands::FULL_KATAKANA);
  EXPECT_SINGLE_SEGMENT("あ", command);

  command.Clear();
  EXPECT_TRUE(session.CompositionModeHalfKatakana(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().mode(), mozc::commands::HALF_KATAKANA);
  EXPECT_SINGLE_SEGMENT("あ", command);

  command.Clear();
  EXPECT_TRUE(session.CompositionModeFullASCII(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().mode(), mozc::commands::FULL_ASCII);
  EXPECT_SINGLE_SEGMENT("あ", command);

  command.Clear();
  EXPECT_TRUE(session.CompositionModeHalfASCII(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().mode(), mozc::commands::HALF_ASCII);
  EXPECT_SINGLE_SEGMENT("あ", command);
}

TEST_F(SessionTest, CompositionModeOutputHasCandidates) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  Segments segments;
  SetAiueo(&segments);
  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);

  command.Clear();
  session.Convert(&command);
  session.ConvertNext(&command);
  EXPECT_TRUE(command.output().has_candidate_window());
  EXPECT_TRUE(command.output().has_preedit());

  command.Clear();
  EXPECT_TRUE(session.CompositionModeHiragana(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().mode(), mozc::commands::HIRAGANA);
  EXPECT_TRUE(command.output().has_candidate_window());
  EXPECT_TRUE(command.output().has_preedit());

  command.Clear();
  EXPECT_TRUE(session.CompositionModeFullKatakana(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().mode(), mozc::commands::FULL_KATAKANA);
  EXPECT_TRUE(command.output().has_candidate_window());
  EXPECT_TRUE(command.output().has_preedit());

  command.Clear();
  EXPECT_TRUE(session.CompositionModeHalfKatakana(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().mode(), mozc::commands::HALF_KATAKANA);
  EXPECT_TRUE(command.output().has_candidate_window());
  EXPECT_TRUE(command.output().has_preedit());

  command.Clear();
  EXPECT_TRUE(session.CompositionModeFullASCII(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().mode(), mozc::commands::FULL_ASCII);
  EXPECT_TRUE(command.output().has_candidate_window());
  EXPECT_TRUE(command.output().has_preedit());

  command.Clear();
  EXPECT_TRUE(session.CompositionModeHalfASCII(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().mode(), mozc::commands::HALF_ASCII);
  EXPECT_TRUE(command.output().has_candidate_window());
  EXPECT_TRUE(command.output().has_preedit());
}

TEST_F(SessionTest, PerformedCommand) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  {
    commands::Command command;
    // IMEOff
    SendSpecialKey(commands::KeyEvent::OFF, &session, &command);
  }
  {
    commands::Command command;
    // IMEOn
    SendSpecialKey(commands::KeyEvent::ON, &session, &command);
  }
  {
    commands::Command command;
    // 'a'
    SendKey("a", &session, &command);
  }
  {
    // SetStartConversion for changing state to Convert.
    Segments segments;
    SetAiueo(&segments);
    const ConversionRequest request = CreateConversionRequest(session);
    FillT13Ns(request, &segments);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    commands::Command command;
    // SPACE
    SendSpecialKey(commands::KeyEvent::SPACE, &session, &command);
  }
  {
    commands::Command command;
    // ENTER
    SendSpecialKey(commands::KeyEvent::ENTER, &session, &command);
  }
}

TEST_F(SessionTest, ResetContext) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  EXPECT_CALL(*converter, ResetConversion(_)).Times(2);
  session.ResetContext(&command);
  EXPECT_FALSE(command.output().consumed());

  Segments segments;
  segments.add_segment()->add_candidate();  // Stub candidate.
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_TRUE(SendKey("A", &session, &command));
  command.Clear();

  EXPECT_CALL(*converter, ResetConversion(_));
  session.ResetContext(&command);
  EXPECT_TRUE(command.output().consumed());
}

TEST_F(SessionTest, ClearUndoOnResetContext) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  // Undo requires capability DELETE_PRECEDING_TEXT.
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);

  commands::Command command;
  Segments segments;

  {  // Create segments
    InsertCharacterChars("aiueo", &session, &command);
    SetAiueo(&segments);
    // Don't use FillT13Ns(). It makes platform dependent segments.
    // TODO(hsumita): Makes FillT13Ns() independent from platforms.
    converter::Candidate* candidate;
    candidate = segments.mutable_segment(0)->add_candidate();
    candidate->value = "aiueo";
    candidate = segments.mutable_segment(0)->add_candidate();
    candidate->value = "AIUEO";
  }

  {
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    command.Clear();
    session.Convert(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_SINGLE_SEGMENT("あいうえお", command);

    EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
        .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
    command.Clear();
    session.Commit(&command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_RESULT("あいうえお", command);

    command.Clear();
    session.ResetContext(&command);

    command.Clear();
    session.Undo(&command);
    // After reset, undo shouldn't run.
    EXPECT_FALSE(command.output().has_preedit());
  }
}

TEST_F(SessionTest, IssueResetConversion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  // Any meaneangless key calls ResetConversion
  EXPECT_CALL(*converter, ResetConversion(_));
  EXPECT_TRUE(SendKey("enter", &session, &command));

  EXPECT_CALL(*converter, ResetConversion(_)).Times(2);
  EXPECT_TRUE(SendKey("space", &session, &command));
}

TEST_F(SessionTest, IssueRevert) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  // Changes the state to PRECOMPOSITION
  session.IMEOn(&command);

  EXPECT_CALL(*converter, RevertConversion(_));
  EXPECT_CALL(*converter, ResetConversion(_));
  session.Revert(&command);
  EXPECT_FALSE(command.output().consumed());
}

TEST_F(SessionTest, TestSendKeyRevertDoesNotModifyConverterOrUndoContext) {
  config::Config config;
  config.set_session_keymap(config::Config::MSIME);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
  InitSessionToPrecomposition(&session);
  SetUndoContext(&session, converter.get());
  SessionTestPeer peer(session);
  const size_t undo_count = peer.undo_contexts_().size();
  ASSERT_GT(undo_count, 0);

  // TEST_SEND_KEY must only report that the application's Backspace passes
  // through; the actual Revert is performed once by SEND_KEY.
  EXPECT_CALL(*converter, RevertConversion(_)).Times(0);
  EXPECT_CALL(*converter, ResetConversion(_)).Times(0);
  commands::Command command;
  ASSERT_TRUE(TestSendKey("Backspace", &session, &command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_EQ(peer.undo_contexts_().size(), undo_count);
  Mock::VerifyAndClearExpectations(converter.get());

  EXPECT_CALL(*converter, RevertConversion(_)).Times(1);
  EXPECT_CALL(*converter, ResetConversion(_)).Times(1);
  ASSERT_TRUE(SendKey("Backspace", &session, &command));
  EXPECT_FALSE(command.output().consumed());
}

TEST_F(SessionTest, CancelKeyForCompositionOrConversionRevertsHistoryAfterCommit) {
  config::Config config;
  config.set_session_keymap(config::Config::MSIME);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
  session.SetConfig(config);
  session.SetKeyMapManager(key_map_manager);
  InitSessionToPrecomposition(&session);

  SetUndoContext(&session, converter.get());
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);

  // Use MS-IME keymap as a representative keymap where Ctrl+Z is assigned to
  // Cancel in composition/conversion states, but not to Revert in
  // precomposition state.  After a commit, a key assigned to Cancel should
  // still rollback the just-learned history and be echoed back so that the
  // application can handle the key event.
  EXPECT_CALL(*converter, RevertConversion(_));
  EXPECT_CALL(*converter, ResetConversion(_));

  commands::Command command;
  ASSERT_TRUE(SetSendKeyCommand("Ctrl z", &command));
  EXPECT_TRUE(session.SendKey(&command));
  EXPECT_FALSE(command.output().consumed());
}

TEST_F(SessionTest, TestSendKeyCancelKeyIsReadOnlyUntilSendKey) {
  config::Config config;
  config.set_session_keymap(config::Config::MSIME);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
  session.SetConfig(config);
  session.SetKeyMapManager(key_map_manager);
  InitSessionToPrecomposition(&session);

  SetUndoContext(&session, converter.get());
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);

  // TSF probes before it actually sends the key. The probe must not change
  // converter learning or its reversible history.
  EXPECT_CALL(*converter, RevertConversion(_)).Times(0);
  EXPECT_CALL(*converter, ResetConversion(_)).Times(0);

  commands::Command command;
  ASSERT_TRUE(SetSendKeyCommand("Ctrl z", &command));
  EXPECT_TRUE(session.TestSendKey(&command));
  EXPECT_FALSE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  Mock::VerifyAndClearExpectations(converter.get());

  EXPECT_CALL(*converter, RevertConversion(_)).Times(1);
  EXPECT_CALL(*converter, ResetConversion(_)).Times(1);
  command.Clear();
  ASSERT_TRUE(SetSendKeyCommand("Ctrl z", &command));
  EXPECT_TRUE(session.SendKey(&command));
  EXPECT_FALSE(command.output().consumed());
}

// A choice is learned once at commit, including when another segment was
// corrected on screen. Punctuation keeps its own learning rollback window.
TEST_F(SessionTest, LiveChoiceLearningAtDirectCommit) {
  struct Case {
    bool corrected;
    bool punctuation;
    const char* value;
  };
  for (const Case& c : {Case{false, true, "阿。"}, Case{true, true, "阿伊。"},
                        Case{true, false, "阿伊"}}) {
    SCOPED_TRACE(c.value);
    MockEngine engine;
    auto converter = CreateEngineConverterMock(&engine);
    Session session(engine);
    InitSessionToPrecomposition(&session);
    SessionTestPeer peer(session);
    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(true);
    config.set_live_conversion_min_key_length(1);
    config.set_use_zenz_live_correction(false);
    config.set_use_auto_conversion(false);
    config.set_use_direct_commit(true);
    config.set_direct_commit_key(config::Config::DIRECT_COMMIT_KUTEN);
    session.SetConfig(config);

    Segments text;
    Segment* first = text.add_segment();
    first->set_key("あ");
    AddCandidate("あ", "亜", first);
    AddCandidate("あ", "阿", first);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(text), Return(true)));
    EXPECT_CALL(*converter, FocusSegmentValue(_, 0, 1)).WillOnce(Return(true));
    commands::Command command;
    InsertCharacterString("あ", "a", &session, &command);
    ASSERT_TRUE(SendKey("Space", &session, &command));
    ASSERT_TRUE(SendKey("Space", &session, &command));
    ASSERT_EQ(GetComposition(command), "阿");
    ASSERT_TRUE(session.context().converter().HasLiveChoices());
    if (c.corrected) {
      Segment* second = text.add_segment();
      second->set_key("い");
      AddCandidate("い", "居", second);
      EXPECT_CALL(*converter, StartConversion(_, _))
          .WillOnce(DoAll(SetArgPointee<1>(text), Return(true)));
      InsertCharacterString("い", "i", &session, &command);
      ASSERT_EQ(GetComposition(command), "阿居");
      peer.zenz_live_visible_generation_() = 1;
      peer.zenz_live_key_() = "あい";
      peer.zenz_live_mozc_value_() = "阿居";
      peer.zenz_live_value_() = "阿伊";
      ASSERT_TRUE(peer.HasVisibleZenzLiveCorrection());
      second->mutable_candidate(0)->value = "伊";
      EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
          .WillOnce(DoAll(SetArgPointee<2>(text),
                          SetArgPointee<3>(SurfacePrefixOutcome::kApplied),
                          Return(true)));
      EXPECT_CALL(*converter, CommitSegmentValue(_, 1, 0))
          .WillOnce(Return(true));
    }
    EXPECT_CALL(*converter, CommitSegmentValue(_, 0, c.corrected ? 0 : 1))
        .WillOnce(Return(true));
    EXPECT_CALL(*converter, FinishConversion(_, _))
        .WillOnce([&](const ConversionRequest& request, Segments* segments) {
          EXPECT_EQ(request.key(), c.corrected ? "あい" : "あ");
          if (c.corrected) {
            ASSERT_EQ(segments->conversion_segments_size(), 2);
            const auto& chosen = segments->conversion_segment(0).candidate(0);
            EXPECT_EQ(chosen.value, "阿");
            EXPECT_NE(chosen.attributes & converter::Attribute::RERANKED, 0);
            EXPECT_EQ(chosen.attributes & converter::Attribute::NO_LEARNING, 0);
            const auto& fix = segments->conversion_segment(1).candidate(0);
            EXPECT_EQ(fix.value, "伊");
            EXPECT_NE(fix.attributes & converter::Attribute::NO_LEARNING, 0);
          }
        });
    if (c.punctuation) {
      InsertCharacterString("。", ".", &session, &command);
    } else {
      ASSERT_TRUE(SendKey("Enter", &session, &command));
    }
    EXPECT_RESULT(c.value, command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_EQ(peer.pending_direct_commit_learning_().pending, c.punctuation);
    if (c.punctuation) {
      EXPECT_EQ(peer.pending_direct_commit_learning_().value,
                c.corrected ? "阿伊" : "阿");
    }
  }
}

TEST_F(SessionTest, PendingDirectCommitLearningIsDiscardedByCancelKeyEchoBack) {
  config::Config config;
  config.set_session_keymap(config::Config::MSIME);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
  session.SetConfig(config);
  session.SetKeyMapManager(key_map_manager);
  InitSessionToPrecomposition(&session);

  commands::Command committed_command;
  committed_command.mutable_output()->mutable_result()->set_key("あめ");
  committed_command.mutable_output()->mutable_result()->set_value("雨");

  ASSERT_TRUE(session_peer.SetPendingDirectCommitLearningFromCommittedResult(
      committed_command, "test_direct_commit"));
  ASSERT_TRUE(session_peer.pending_direct_commit_learning_().pending);

  commands::Command command;
  ASSERT_TRUE(SetSendKeyCommand("Ctrl z", &command));
  EXPECT_TRUE(session.SendKey(&command));

  EXPECT_FALSE(command.output().consumed());
  EXPECT_FALSE(session_peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest,
       TestSendKeyPendingDirectCommitLearningIsPreservedUntilSendKey) {
  config::Config config;
  config.set_session_keymap(config::Config::MSIME);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
  session.SetConfig(config);
  session.SetKeyMapManager(key_map_manager);
  InitSessionToPrecomposition(&session);

  commands::Command committed_command;
  committed_command.mutable_output()->mutable_result()->set_key("あめ");
  committed_command.mutable_output()->mutable_result()->set_value("雨");

  ASSERT_TRUE(session_peer.SetPendingDirectCommitLearningFromCommittedResult(
      committed_command, "test_direct_commit"));
  ASSERT_TRUE(session_peer.pending_direct_commit_learning_().pending);

  commands::Command command;
  ASSERT_TRUE(SetSendKeyCommand("Ctrl z", &command));
  EXPECT_TRUE(session.TestSendKey(&command));

  EXPECT_FALSE(command.output().consumed());
  EXPECT_TRUE(session_peer.pending_direct_commit_learning_().pending);

  command.Clear();
  ASSERT_TRUE(SetSendKeyCommand("Ctrl z", &command));
  EXPECT_TRUE(session.SendKey(&command));
  EXPECT_FALSE(session_peer.pending_direct_commit_learning_().pending);
}

TEST_F(SessionTest, TestSendKeyDoesNotResetActiveZeroQuerySuggestion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  commands::Request request;
  commands::Command command;
  SetupZeroQuerySuggestion(&session, &request, &command, converter.get());
  ASSERT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  ASSERT_TRUE(session.context().converter().IsActive());

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_session_keymap(config::Config::CUSTOM);
  config.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Precomposition\tCtrl Shift Backspace\tCancelLastLearning\n");
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
  Mock::VerifyAndClearExpectations(converter.get());

  EXPECT_CALL(*converter, ResetConversion(_)).Times(0);
  command.Clear();
  ASSERT_TRUE(TestSendKey("Ctrl Shift Backspace", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_TRUE(session.context().converter().IsActive());
}

// Undo command must call RervertConversion
TEST_F(SessionTest, Issue3428520) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  // Undo requires capability DELETE_PRECEDING_TEXT.
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);

  commands::Command command;
  Segments segments;
  SetAiueo(&segments);

  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));
  InsertCharacterChars("aiueo", &session, &command);
  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);

  EXPECT_CALL(*converter, StartConversion(_, _)).WillOnce(Return(true));
  command.Clear();
  session.Convert(&command);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_SINGLE_SEGMENT("あいうえお", command);

  EXPECT_CALL(*converter, CommitSegmentValue(_, _, _)).WillOnce(Return(true));
  EXPECT_CALL(*converter, FinishConversion(_, _));
  command.Clear();
  session.Commit(&command);
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_RESULT("あいうえお", command);

  // RevertConversion must be called.
  EXPECT_CALL(*converter, RevertConversion(_));
  command.Clear();
  session.Undo(&command);
}

// Revert command must clear the undo context.
TEST_F(SessionTest, Issue5742293) {
  config::Config config;
  config.set_session_keymap(config::Config::MSIME);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
  session.SetConfig(config);
  session.SetKeyMapManager(key_map_manager);
  InitSessionToPrecomposition(&session);

  // Undo requires capability DELETE_PRECEDING_TEXT.
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);

  SetUndoContext(&session, converter.get());

  commands::Command command;

  // BackSpace key event issues Revert command, which should clear the undo
  // context.
  EXPECT_TRUE(SendKey("Backspace", &session, &command));

  // Ctrl+BS should be consumed as UNDO.
  EXPECT_TRUE(TestSendKey("Ctrl Backspace", &session, &command));

  EXPECT_FALSE(command.output().consumed());
}

TEST_F(SessionTest, AutoConversion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Segments segments;
  SetAiueo(&segments);
  ConversionRequest default_request;
  FillT13Ns(default_request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));

  // Auto Off
  config::Config config;
  config.set_use_auto_conversion(false);
  {
    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    commands::Command command;

    // The last "." is a triggering key for auto conversion
    InsertCharacterChars("tesuto.", &session, &command);

    EXPECT_SINGLE_SEGMENT_AND_KEY("てすと。", "てすと。", command);
  }
  {
    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    commands::Command command;

    // The last "." is a triggering key for auto conversion
    InsertCharacterString("てすと。", "wrs/", &session, &command);

    EXPECT_SINGLE_SEGMENT_AND_KEY("てすと。", "てすと。", command);
  }

  // Auto On
  config.set_use_auto_conversion(true);
  {
    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);

    commands::Command command;

    // The last "." is a triggering key for auto conversion
    InsertCharacterChars("tesuto.", &session, &command);

    EXPECT_SINGLE_SEGMENT_AND_KEY("あいうえお", "あいうえお", command);
  }
  {
    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);

    commands::Command command;

    // The last "." is a triggering key for auto conversion
    InsertCharacterString("てすと。", "wrs/", &session, &command);

    EXPECT_SINGLE_SEGMENT_AND_KEY("あいうえお", "あいうえお", command);
  }

  // Don't trigger auto conversion for the pattern number + "."
  {
    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    commands::Command command;

    // The last "." is a triggering key for auto conversion
    InsertCharacterChars("123.", &session, &command);

    EXPECT_SINGLE_SEGMENT_AND_KEY("123．", "123．", command);
  }

  // Don't trigger auto conversion for the ".."
  {
    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    commands::Command command;

    // The last "." is a triggering key for auto conversion
    InsertCharacterChars("..", &session, &command);

    EXPECT_SINGLE_SEGMENT_AND_KEY("。。", "。。", command);
  }

  {
    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    commands::Command command;

    // The last "." is a triggering key for auto conversion
    InsertCharacterString("１２３。", "123.", &session, &command);

    EXPECT_SINGLE_SEGMENT_AND_KEY("123．", "123．", command);
  }

  // Don't trigger auto conversion for "." only.
  {
    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    commands::Command command;

    // The last "." is a triggering key for auto conversion
    InsertCharacterChars(".", &session, &command);

    EXPECT_SINGLE_SEGMENT_AND_KEY("。", "。", command);
  }

  {
    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    commands::Command command;

    // The last "." is a triggering key for auto conversion
    InsertCharacterString("。", "/", &session, &command);

    EXPECT_SINGLE_SEGMENT_AND_KEY("。", "。", command);
  }

  // Do auto conversion even if romanji-table is modified.
  {
    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);

    // Modify romanji-table to convert "zz" -> "。"
    auto zz_table = std::make_shared<composer::Table>();
    zz_table->AddRule("te", "て", "");
    zz_table->AddRule("su", "す", "");
    zz_table->AddRule("to", "と", "");
    zz_table->AddRule("zz", "。", "");
    session.get_internal_composer_only_for_unittest()->SetTable(zz_table);

    // The last "zz" is converted to "." and triggering key for auto conversion
    commands::Command command;
    InsertCharacterChars("tesutozz", &session, &command);

    EXPECT_SINGLE_SEGMENT_AND_KEY("あいうえお", "あいうえお", command);
  }

  {
    const char trigger_key[] = ".,?!";

    // try all possible patterns.
    for (int kana_mode = 0; kana_mode < 2; ++kana_mode) {
      for (int onoff = 0; onoff < 2; ++onoff) {
        for (int pattern = 0; pattern <= 16; ++pattern) {
          config.set_use_auto_conversion(onoff != 0);
          config.set_auto_conversion_key(pattern);

          int flag[4];
          flag[0] = static_cast<int>(config.auto_conversion_key() &
                                     config::Config::AUTO_CONVERSION_KUTEN);
          flag[1] = static_cast<int>(config.auto_conversion_key() &
                                     config::Config::AUTO_CONVERSION_TOUTEN);
          flag[2] =
              static_cast<int>(config.auto_conversion_key() &
                               config::Config::AUTO_CONVERSION_QUESTION_MARK);
          flag[3] = static_cast<int>(
              config.auto_conversion_key() &
              config::Config::AUTO_CONVERSION_EXCLAMATION_MARK);

          for (int i = 0; i < 4; ++i) {
            Session session(engine);
            session.SetConfig(config);
            InitSessionToPrecomposition(&session);
            commands::Command command;

            if (kana_mode) {
              std::string key = "てすと";
              key += trigger_key[i];
              InsertCharacterString(key, "wst/", &session, &command);
            } else {
              std::string key = "tesuto";
              key += trigger_key[i];
              InsertCharacterChars(key, &session, &command);
            }
            EXPECT_TRUE(command.output().has_preedit());
            EXPECT_EQ(command.output().preedit().segment_size(), 1);
            EXPECT_TRUE(command.output().preedit().segment(0).has_value());
            EXPECT_TRUE(command.output().preedit().segment(0).has_key());

            if (onoff > 0 && flag[i] > 0) {
              EXPECT_EQ(command.output().preedit().segment(0).key(),
                        "あいうえお");
            } else {
              // Not "あいうえお"
              EXPECT_NE(command.output().preedit().segment(0).key(),
                        "あいうえお");
            }
          }
        }
      }
    }
  }
}

TEST_F(SessionTest, DirectCommitAfterCustomRomajiPunctuation) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  config::Config config;
  config.set_use_auto_conversion(false);
  config.set_use_direct_commit(true);
  config.set_direct_commit_key(
      config::Config::DIRECT_COMMIT_KUTEN |
      config::Config::DIRECT_COMMIT_TOUTEN |
      config::Config::DIRECT_COMMIT_QUESTION_MARK |
      config::Config::DIRECT_COMMIT_EXCLAMATION_MARK |
      config::Config::DIRECT_COMMIT_OPEN_BRACKET |
      config::Config::DIRECT_COMMIT_CLOSE_BRACKET |
      config::Config::DIRECT_COMMIT_MIDDLE_DOT);

  auto table = std::make_shared<composer::Table>();
  table->AddRule("te", "て", "");
  table->AddRule("su", "す", "");
  table->AddRule("to", "と", "");
  table->AddRule("zz", "。", "");
  table->AddRule("cc", "、", "");
  table->AddRule("qq", "？", "");
  table->AddRule("ee", "！", "");
  table->AddRule("md", "・", "");

  {
    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    session.get_internal_composer_only_for_unittest()->SetTable(table);

    commands::Command command;
    InsertCharacterChars("tesutozz", &session, &command);

    EXPECT_RESULT("てすと。", command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  }

  {
    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    session.get_internal_composer_only_for_unittest()->SetTable(table);

    commands::Command command;
    InsertCharacterChars("tesutocc", &session, &command);

    EXPECT_RESULT("てすと、", command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  }

  {
    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    session.get_internal_composer_only_for_unittest()->SetTable(table);

    commands::Command command;
    InsertCharacterChars("tesutoqq", &session, &command);

    EXPECT_RESULT("てすと？", command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  }

  {
    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    session.get_internal_composer_only_for_unittest()->SetTable(table);

    commands::Command command;
    InsertCharacterChars("tesutoee", &session, &command);

    EXPECT_RESULT("てすと！", command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  }

  {
    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    session.get_internal_composer_only_for_unittest()->SetTable(table);

    commands::Command command;
    InsertCharacterChars("tesutomd", &session, &command);

    EXPECT_RESULT("てすと・", command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  }

}

TEST_F(SessionTest, DirectCommitAfterCustomRomajiPunctuationRespectsConfig) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  config::Config config;
  config.set_use_auto_conversion(false);
  config.set_use_direct_commit(true);
  config.set_direct_commit_key(config::Config::DIRECT_COMMIT_TOUTEN);

  auto table = std::make_shared<composer::Table>();
  table->AddRule("te", "て", "");
  table->AddRule("su", "す", "");
  table->AddRule("to", "と", "");
  table->AddRule("zz", "。", "");
  table->AddRule("cc", "、", "");
  table->AddRule("md", "・", "");

  {
    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    session.get_internal_composer_only_for_unittest()->SetTable(table);

    commands::Command command;
    InsertCharacterChars("tesutozz", &session, &command);

    EXPECT_SINGLE_SEGMENT("てすと。", command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  }

  {
    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    session.get_internal_composer_only_for_unittest()->SetTable(table);

    commands::Command command;
    InsertCharacterChars("tesutocc", &session, &command);

    EXPECT_RESULT("てすと、", command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  }

  {
    Session session(engine);
    session.SetConfig(config);
    InitSessionToPrecomposition(&session);
    session.get_internal_composer_only_for_unittest()->SetTable(table);

    commands::Command command;
    InsertCharacterChars("tesutomd", &session, &command);

    EXPECT_SINGLE_SEGMENT("てすと・", command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  }
}

// The middle-dot direct-commit key follows the symbol method, with live
// conversion shown at once (no delay): where / types ・, it commits the live
// text with ・; where / types /, it is typed into the reading.
TEST_F(SessionTest, LiveConversionMiddleDotSlashTriggerFollowsSymbolMethod) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Segments kyou;
  Segment* kyou_segment = kyou.add_segment();
  kyou_segment->set_key("きょうは");
  converter::Candidate* kyou_candidate = kyou_segment->add_candidate();
  kyou_candidate->key = kyou_candidate->content_key = "きょうは";
  kyou_candidate->value = kyou_candidate->content_value = "今日は";
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(kyou), Return(true)));
  for (const bool middle_dot : {true, false}) {
    SCOPED_TRACE(middle_dot);
    Session session(engine);
    InitSessionToPrecomposition(&session);
    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(true);
    config.set_live_conversion_min_key_length(1);
    config.set_use_direct_commit(true);
    config.set_symbol_method(middle_dot
                                 ? config::Config::CORNER_BRACKET_MIDDLE_DOT
                                 : config::Config::SQUARE_BRACKET_SLASH);
    config.set_direct_commit_key(config::Config::DIRECT_COMMIT_MIDDLE_DOT);
    session.SetConfig(config);
    auto table = std::make_shared<composer::Table>();
    table->InitializeWithRequestAndConfig(
        commands::Request::default_instance(), config);
    session.SetTable(table);

    commands::Command command;
    InsertCharacterChars("kyouha", &session, &command);
    // Shown at once, with no delay.
    EXPECT_FALSE(command.output().has_callback());
    command.Clear();
    ASSERT_TRUE(SendKey("/", &session, &command));
    if (middle_dot) {
      EXPECT_RESULT("今日は・", command);
      EXPECT_FALSE(command.output().has_preedit());
      EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
    } else {
      EXPECT_FALSE(command.output().has_result());
      EXPECT_TRUE(command.output().has_preedit());
    }
  }
}

TEST_F(SessionTest, InputSpaceWithKatakanaMode) {
  // This is a unittest against http://b/3203944.
  // Input mode should not be changed when a space key is typed.

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  EXPECT_TRUE(session.CompositionModeHiragana(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().mode(), mozc::commands::HIRAGANA);

  SetSendKeyCommand("Space", &command);
  command.mutable_input()->mutable_key()->set_mode(commands::FULL_KATAKANA);
  EXPECT_TRUE(session.SendKey(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT("　", command);
  EXPECT_EQ(command.output().mode(), mozc::commands::FULL_KATAKANA);
}

TEST_F(SessionTest, AlphanumericOfSSH) {
  // This is a unittest against http://b/3199626
  // 'ssh' (っsh) + F10 should be 'ssh'.

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("ssh", &session, &command);
  EXPECT_EQ(GetComposition(command), "っsh");

  Segments segments;
  // Set a dummy segments for ConvertToHalfASCII.
  {
    Segment* segment;
    segment = segments.add_segment();
    segment->set_key("っsh");

    segment->add_candidate()->value = "[SSH]";
  }
  const ConversionRequest request = CreateConversionRequest(session);
  FillT13Ns(request, &segments);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  command.Clear();
  EXPECT_TRUE(session.ConvertToHalfASCII(&command));
  EXPECT_SINGLE_SEGMENT("ssh", command);
}

TEST_F(SessionTest, KeitaiInputToggle) {
  config::Config config;
  config.set_session_keymap(config::Config::MSIME);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
  session.SetConfig(config);
  session.SetKeyMapManager(key_map_manager);

  InitSessionToPrecomposition(&session, *mobile_request_);
  commands::Command command;

  SendKey("1", &session, &command);
  // "あ|"
  EXPECT_EQ(command.output().preedit().segment(0).value(), "あ");
  EXPECT_EQ(command.output().preedit().cursor(), 1);

  SendKey("1", &session, &command);
  // "い|"
  EXPECT_EQ(command.output().preedit().segment(0).value(), "い");
  EXPECT_EQ(command.output().preedit().cursor(), 1);

  SendKey("1", &session, &command);
  SendKey("1", &session, &command);
  SendKey("1", &session, &command);
  SendKey("1", &session, &command);
  SendKey("1", &session, &command);
  SendKey("1", &session, &command);
  SendKey("1", &session, &command);
  SendKey("1", &session, &command);
  SendKey("1", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "あ");
  EXPECT_EQ(command.output().preedit().cursor(), 1);

  SendKey("2", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "あか");
  EXPECT_EQ(command.output().preedit().cursor(), 2);

  SendKey("2", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "あき");
  EXPECT_EQ(command.output().preedit().cursor(), 2);

  SendKey("*", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "あぎ");
  EXPECT_EQ(command.output().preedit().cursor(), 2);

  SendKey("*", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "あき");
  EXPECT_EQ(command.output().preedit().cursor(), 2);

  SendKey("3", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "あきさ");
  EXPECT_EQ(command.output().preedit().cursor(), 3);

  SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "あきさ");
  EXPECT_EQ(command.output().preedit().cursor(), 3);

  SendKey("3", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "あきささ");
  EXPECT_EQ(command.output().preedit().cursor(), 4);

  SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "あきささ");
  EXPECT_EQ(command.output().preedit().cursor(), 3);

  SendKey("4", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "あきさたさ");
  EXPECT_EQ(command.output().preedit().cursor(), 4);

  SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "あきさたさ");
  EXPECT_EQ(command.output().preedit().cursor(), 3);

  SendKey("*", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "あきざたさ");
  EXPECT_EQ(command.output().preedit().cursor(), 3);

  // Test for End key
  SendSpecialKey(commands::KeyEvent::END, &session, &command);
  SendKey("6", &session, &command);
  SendKey("6", &session, &command);
  SendSpecialKey(commands::KeyEvent::END, &session, &command);
  SendKey("6", &session, &command);
  SendKey("*", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "あきざたさひば");
  EXPECT_EQ(command.output().preedit().cursor(), 7);

  // Test for Right key
  SendSpecialKey(commands::KeyEvent::END, &session, &command);
  SendKey("6", &session, &command);
  SendKey("6", &session, &command);
  SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
  SendKey("6", &session, &command);
  SendKey("*", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(),
            "あきざたさひばひば");
  EXPECT_EQ(command.output().preedit().cursor(), 9);

  // Test for Left key
  SendSpecialKey(commands::KeyEvent::END, &session, &command);
  SendKey("6", &session, &command);
  SendKey("6", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(),
            "あきざたさひばひばひ");
  SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
  SendKey("6", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(),
            "あきざたさひばひばはひ");
  SendKey("*", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(),
            "あきざたさひばひばばひ");
  EXPECT_EQ(command.output().preedit().cursor(), 10);

  // Test for Home key
  SendSpecialKey(commands::KeyEvent::HOME, &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(),
            "あきざたさひばひばばひ");
  SendKey("6", &session, &command);
  SendKey("*", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(),
            "ばあきざたさひばひばばひ");
  EXPECT_EQ(command.output().preedit().cursor(), 1);

  SendSpecialKey(commands::KeyEvent::END, &session, &command);
  SendKey("5", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(),
            "ばあきざたさひばひばばひな");
  SendKey("*", &session, &command);  // no effect
  EXPECT_EQ(command.output().preedit().segment(0).value(),
            "ばあきざたさひばひばばひな");
  EXPECT_EQ(command.output().preedit().cursor(), 13);
}

TEST_F(SessionTest, KeitaiInputFlick) {
  config::Config config;
  config.set_session_keymap(config::Config::MSIME);
  mobile_request_->set_special_romanji_table(Request::TWELVE_KEYS_TO_HIRAGANA);
  commands::Command command;

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  {
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session, *mobile_request_);
    InsertCharacterCodeAndString('6', "は", &session, &command);
    InsertCharacterCodeAndString('3', "し", &session, &command);
    SendKey("*", &session, &command);
    InsertCharacterCodeAndString('3', "ょ", &session, &command);
    InsertCharacterCodeAndString('1', "う", &session, &command);
    EXPECT_EQ(command.output().preedit().segment(0).value(), "はじょう");
    Mock::VerifyAndClearExpectations(converter.get());
  }

  {
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session, *mobile_request_);

    SendKey("6", &session, &command);
    SendKey("3", &session, &command);
    SendKey("3", &session, &command);
    SendKey("*", &session, &command);
    InsertCharacterCodeAndString('3', "ょ", &session, &command);
    InsertCharacterCodeAndString('1', "う", &session, &command);
    EXPECT_EQ(command.output().preedit().segment(0).value(), "はじょう");
    Mock::VerifyAndClearExpectations(converter.get());
  }

  {
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session, *mobile_request_);

    SendKey("1", &session, &command);
    SendKey("2", &session, &command);
    SendKey("3", &session, &command);
    SendKey("3", &session, &command);
    EXPECT_EQ(command.output().preedit().segment(0).value(), "あかし");
    InsertCharacterCodeAndString('5', "の", &session, &command);
    InsertCharacterCodeAndString('2', "く", &session, &command);
    InsertCharacterCodeAndString('3', "し", &session, &command);
    EXPECT_EQ(command.output().preedit().segment(0).value(), "あかしのくし");
    SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
    SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
    SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
    SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
    SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
    SendKey("9", &session, &command);
    SendKey("9", &session, &command);
    SendKey("9", &session, &command);
    SendKey("9", &session, &command);
    SendKey("9", &session, &command);
    SendKey("9", &session, &command);
    SendKey("9", &session, &command);
    SendKey("9", &session, &command);
    SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
    SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
    InsertCharacterCodeAndString('0', "ん", &session, &command);
    SendSpecialKey(commands::KeyEvent::END, &session, &command);
    SendKey("1", &session, &command);
    SendKey("1", &session, &command);
    SendKey("1", &session, &command);
    SendKey("*", &session, &command);
    SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
    InsertCharacterCodeAndString('8', "ゆ", &session, &command);
    SendKey("*", &session, &command);
    SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
    SendKey("*", &session, &command);
    SendKey("*", &session, &command);
    EXPECT_EQ(command.output().preedit().segment(0).value(),
              "あるかしんのくしゅう");
    SendSpecialKey(commands::KeyEvent::HOME, &session, &command);
    SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
    SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
    InsertCharacterCodeAndString('6', "は", &session, &command);
    SendKey("*", &session, &command);
    SendKey("*", &session, &command);
    SendKey("*", &session, &command);
    SendKey("*", &session, &command);
    SendKey("*", &session, &command);
    SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
    SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
    SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
    SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
    SendKey("6", &session, &command);
    SendKey("6", &session, &command);
    SendKey("6", &session, &command);
    EXPECT_EQ(command.output().preedit().segment(0).value(),
              "あるぱかしんのふくしゅう");
    Mock::VerifyAndClearExpectations(converter.get());
  }
}

TEST_F(SessionTest, ToggleFlick) {
  config::Config config;
  config.set_session_keymap(config::Config::MSIME);
  mobile_request_->set_special_romanji_table(Request::TOGGLE_FLICK_TO_HIRAGANA);
  commands::Command command;

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  {
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session, *mobile_request_);
    InsertCharacterChars("6d*888888;", &session, &command);
    EXPECT_EQ(command.output().preedit().segment(0).value(), "はじょう");
    Mock::VerifyAndClearExpectations(converter.get());
  }
  {
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session, *mobile_request_);

    InsertCharacterChars("1233", &session, &command);  // Toggle
    EXPECT_EQ(command.output().preedit().segment(0).value(), "あかし");
    EXPECT_TRUE(command.output().preedit().is_toggleable());

    InsertCharacterChars("%bd", &session, &command);  // Flick
    EXPECT_EQ(command.output().preedit().segment(0).value(), "あかしのくし");
    EXPECT_FALSE(command.output().preedit().is_toggleable());
    EXPECT_EQ(command.output().preedit().cursor(), 6);

    SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
    EXPECT_FALSE(command.output().preedit().is_toggleable());
    EXPECT_EQ(command.output().preedit().cursor(), 5);

    SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
    SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
    SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
    SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
    EXPECT_EQ(command.output().preedit().cursor(), 1);
    EXPECT_FALSE(command.output().preedit().is_toggleable());

    InsertCharacterChars("99999999", &session, &command);
    EXPECT_EQ(command.output().preedit().segment(0).value(), "あるかしのくし");
    EXPECT_EQ(command.output().preedit().cursor(), 2);

    SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
    SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
    EXPECT_EQ(command.output().preedit().cursor(), 4);

    InsertCharacterChars("/", &session, &command);
    EXPECT_EQ(command.output().preedit().segment(0).value(),
              "あるかしんのくし");

    SendSpecialKey(commands::KeyEvent::END, &session, &command);
    EXPECT_EQ(command.output().preedit().cursor(), 8);
    EXPECT_FALSE(command.output().preedit().is_toggleable());

    InsertCharacterChars("111*", &session, &command);
    EXPECT_EQ(command.output().preedit().segment(0).value(),
              "あるかしんのくしぅ");

    SendSpecialKey(commands::KeyEvent::LEFT, &session, &command);
    InsertCharacterChars("u*", &session, &command);
    EXPECT_EQ(command.output().preedit().segment(0).value(),
              "あるかしんのくしゅぅ");

    SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
    InsertCharacterChars("**", &session, &command);
    EXPECT_EQ(command.output().preedit().segment(0).value(),
              "あるかしんのくしゅう");

    SendSpecialKey(commands::KeyEvent::HOME, &session, &command);
    SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
    SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
    InsertCharacterChars("6*****", &session, &command);
    EXPECT_EQ(command.output().preedit().segment(0).value(),
              "あるぱかしんのくしゅう");

    SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
    SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
    SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
    SendSpecialKey(commands::KeyEvent::RIGHT, &session, &command);
    InsertCharacterChars("n", &session, &command);
    EXPECT_EQ(command.output().preedit().segment(0).value(),
              "あるぱかしんのふくしゅう");
    EXPECT_FALSE(command.output().preedit().is_toggleable());
    Mock::VerifyAndClearExpectations(converter.get());
  }
}

TEST_F(SessionTest, CommitCandidateAt2ndOf3Segments) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("nekonoshippowonuita", &session, &command);

  {  // Segments as conversion result.
    Segments segments;
    Segment* segment;
    converter::Candidate* candidate;

    segment = segments.add_segment();
    segment->set_key("ねこの");
    candidate = segment->add_candidate();
    candidate->value = "猫の";

    segment = segments.add_segment();
    segment->set_key("しっぽを");
    candidate = segment->add_candidate();
    candidate->value = "しっぽを";

    segment = segments.add_segment();
    segment->set_key("ぬいた");
    candidate = segment->add_candidate();
    candidate->value = "抜いた";

    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  }

  command.Clear();
  session.Convert(&command);
  // "[猫の]|しっぽを|抜いた"

  command.Clear();
  session.SegmentFocusRight(&command);
  // "猫の|[しっぽを]|抜いた"

  {  // Segments as result of CommitHeadToFocusedSegments
    Segments segments;
    Segment* segment;
    converter::Candidate* candidate;

    segment = segments.add_segment();
    segment->set_key("ぬいた");
    candidate = segment->add_candidate();
    candidate->value = "抜いた";

    EXPECT_CALL(*converter, CommitSegments(_, _))
        .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
  }

  command.Clear();
  command.mutable_input()->mutable_command()->set_id(0);
  ASSERT_TRUE(session.CommitCandidate(&command));
  EXPECT_PREEDIT("抜いた", command);
  EXPECT_SINGLE_SEGMENT_AND_KEY("抜いた", "ぬいた", command);
  EXPECT_RESULT("猫のしっぽを", command);
}

TEST_F(SessionTest, CommitCandidateAt3rdOf3Segments) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("nekonoshippowonuita", &session, &command);

  {  // Segments as conversion result.
    Segments segments;
    Segment* segment;
    converter::Candidate* candidate;

    segment = segments.add_segment();
    segment->set_key("ねこの");
    candidate = segment->add_candidate();
    candidate->value = "猫の";

    segment = segments.add_segment();
    segment->set_key("しっぽを");
    candidate = segment->add_candidate();
    candidate->value = "しっぽを";

    segment = segments.add_segment();
    segment->set_key("ぬいた");
    candidate = segment->add_candidate();
    candidate->value = "抜いた";

    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  }

  command.Clear();
  session.Convert(&command);
  // "[猫の]|しっぽを|抜いた"

  command.Clear();
  session.SegmentFocusRight(&command);
  session.SegmentFocusRight(&command);
  // "猫の|しっぽを|[抜いた]"

  command.Clear();
  command.mutable_input()->mutable_command()->set_id(0);
  ASSERT_TRUE(session.CommitCandidate(&command));
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_RESULT("猫のしっぽを抜いた", command);
}

// Both un-focused and focused desktop suggestion commits must carry the
// verified-learning request, and the focused path must preserve the displayed
// candidate ID without calling Predict() again. Use unrelated synthetic text.
TEST_F(SessionTest, ExplicitDesktopSuggestionCommitKeepsLearningProvenance) {
  for (const bool focus_first : {false, true}) {
    MockEngine engine;
    std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
    Session session(engine);
    InitSessionToPrecomposition(&session);

    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(false);
    session.SetConfig(config);

    Segments suggestions;
    Segment* segment = suggestions.add_segment();
    segment->set_key("あ");
    AddCandidate("あ", "亜", segment);
    AddCandidate("あおぞら", "青空", segment);

    EXPECT_CALL(*converter, StartPrediction(_, _))
        .WillRepeatedly(DoAll(SetArgPointee<1>(suggestions), Return(true)));
    commands::Command command;
    ASSERT_TRUE(SendKey("a", &session, &command));
    ASSERT_TRUE(command.output().has_candidate_window());
    ASSERT_GE(command.output().candidate_window().candidate_size(), 2);
    ASSERT_EQ(command.output().candidate_window().candidate(1).value(),
              "青空");
    const int candidate_id =
        command.output().candidate_window().candidate(1).id();

    // The choice was already displayed: re-prediction could reuse the same
    // integer ID for a different semantic candidate.
    Mock::VerifyAndClearExpectations(converter.get());
    EXPECT_CALL(*converter, StartPrediction(_, _)).Times(0);
    EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
        .Times(0);
    EXPECT_CALL(*converter, PrependCandidates(_, _, _)).Times(0);
    if (focus_first) {
      EXPECT_CALL(*converter, FocusSegmentValue(_, 0, _))
          .WillRepeatedly(Return(true));
      command.Clear();
      SetSendCommandCommand(commands::SessionCommand::SELECT_CANDIDATE,
                            &command);
      command.mutable_input()->mutable_command()->set_id(candidate_id);
      ASSERT_TRUE(session.SendCommand(&command));
      ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
    }

    Segments selected = suggestions;
    selected.mutable_conversion_segment(0)->move_candidate(1, 0);
    EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _))
        .WillOnce(DoAll(SetArgPointee<0>(selected), Return(true)));
    bool saw_learning = false;
    EXPECT_CALL(*converter, FinishConversion(_, _))
        .WillOnce(Invoke([&saw_learning](const ConversionRequest& request,
                                        Segments* segments) {
          saw_learning =
              request.options().enable_verified_suggestion_segment_learning &&
              request.options().enable_user_history_for_conversion &&
              request.request_type() == ConversionRequest::CONVERSION;
          segments->clear_conversion_segments();
        }));
    command.Clear();
    SetSendCommandCommand(commands::SessionCommand::SUBMIT_CANDIDATE,
                          &command);
    command.mutable_input()->mutable_command()->set_id(candidate_id);
    ASSERT_TRUE(session.SendCommand(&command));
    EXPECT_TRUE(saw_learning);
    EXPECT_RESULT("青空", command);
  }
}

// Focusing an explicitly displayed suggestion must not prevent the
// historical end-of-list transition into the expanded prediction list.
// ↓ moves on in the list (Space there opens the conversion candidates of the
// prediction chosen).
// The transition is intentional: Predict() clears suggestion provenance.
TEST_F(SessionTest, FocusedSuggestionCanExpandMatchingPrediction) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  session.SetConfig(config);

  Segments suggestions;
  Segment* segment = suggestions.add_segment();
  segment->set_key("あ");
  AddCandidate("あ", "亜", segment);
  AddCandidate("あおぞら", "青空", segment);
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(suggestions), Return(true)));
  commands::Command command;
  ASSERT_TRUE(SendKey("a", &session, &command));
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 2);
  const int last_id = command.output().candidate_window().candidate(1).id();

  EXPECT_CALL(*converter, FocusSegmentValue(_, 0, _))
      .WillRepeatedly(Return(true));
  command.Clear();
  SetSendCommandCommand(commands::SessionCommand::SELECT_CANDIDATE, &command);
  command.mutable_input()->mutable_command()->set_id(last_id);
  ASSERT_TRUE(session.SendCommand(&command));
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);

  // Navigating beyond the last displayed suggestion expands the list only
  // when the held suggestion key matches the current composer reading.
  Segments expanded;
  Segment* next = expanded.add_segment();
  next->set_key("あ");
  AddCandidate("あ", "亜", next);
  AddCandidate("あおぞら", "青空", next);
  AddCandidate("あさ", "朝", next);
  EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .WillOnce(DoAll(SetArgPointee<2>(expanded), Return(true)));
  command.Clear();
  ASSERT_TRUE(SendKey("Down", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
}

// Prediction expansion must not reuse an index from the previous suggestion
// list after it has been rebuilt. A surviving candidate is tracked by exact
// reading/surface, and a failed or empty expansion retains the held list.
TEST_F(SessionTest, FocusedSuggestionExpansionSurvivesReplacementEdgeCases) {
  for (int scenario = 0; scenario < 5; ++scenario) {
    MockEngine engine;
    std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
    Session session(engine);
    InitSessionToPrecomposition(&session);

    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(false);
    session.SetConfig(config);

    Segments suggestions;
    Segment* first = suggestions.add_segment();
    first->set_key("あ");
    AddCandidate("あ", "亜", first);
    AddCandidate("あおぞら", "青空", first);
    AddCandidate("あさ", "朝", first);
    EXPECT_CALL(*converter, StartPrediction(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(suggestions), Return(true)));

    commands::Command command;
    ASSERT_TRUE(SendKey("a", &session, &command));
    ASSERT_TRUE(command.output().has_candidate_window());
    ASSERT_EQ(command.output().candidate_window().candidate_size(), 3);
    const int last_id = command.output().candidate_window().candidate(2).id();

    EXPECT_CALL(*converter, FocusSegmentValue(_, 0, _))
        .WillRepeatedly(Return(true));
    command.Clear();
    SetSendCommandCommand(commands::SessionCommand::SELECT_CANDIDATE,
                          &command);
    command.mutable_input()->mutable_command()->set_id(last_id);
    ASSERT_TRUE(session.SendCommand(&command));
    ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);

    // Scenario 0: the previously focused candidate moves to index 0 while
    // the expanded list shrinks from three to two entries.
    // Scenario 1: that candidate disappears altogether.
    // Scenario 2: predictor reports success but returns zero segments.
    // Scenario 3: predictor reports failure even after returning a segment.
    // Scenario 4: predictor returns a segment without any candidates.
    Segments replacement;
    if (scenario != 2) {
      Segment* next = replacement.add_segment();
      next->set_key("あ");
      if (scenario == 0) {
        AddCandidate("あさ", "朝", next);
        AddCandidate("あ", "亜", next);
      } else if (scenario == 1) {
        AddCandidate("あ", "阿", next);
      } else if (scenario == 3) {
        AddCandidate("あか", "赤", next);
      }
    }
    EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
        .WillOnce(DoAll(SetArgPointee<2>(replacement),
                        Return(scenario != 3)));
    command.Clear();
    ASSERT_TRUE(SendKey("Down", &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
    EXPECT_PREEDIT(scenario == 1 ? "阿" : "亜", command);
    ASSERT_TRUE(command.output().has_candidate_window());
    EXPECT_EQ(command.output().candidate_window().candidate_size(),
              scenario == 0 ? 2 : (scenario == 1 ? 1 : 3));

    if (scenario == 3) {
      // A failed expansion still leaves this as a focused suggestion, so the
      // verified-suggestion learning provenance must survive until commit.
      EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _))
          .WillOnce(DoAll(SetArgPointee<0>(suggestions), Return(true)));
      bool saw_learning = false;
      EXPECT_CALL(*converter, FinishConversion(_, _))
          .WillOnce(Invoke([&saw_learning](const ConversionRequest& request,
                                          Segments* segments) {
            saw_learning =
                request.options().enable_verified_suggestion_segment_learning;
            segments->clear_conversion_segments();
          }));
      command.Clear();
      SetSendCommandCommand(commands::SessionCommand::SUBMIT_CANDIDATE,
                            &command);
      command.mutable_input()->mutable_command()->set_id(0);
      ASSERT_TRUE(session.SendCommand(&command));
      EXPECT_TRUE(saw_learning);
    }
  }
}

TEST_F(SessionTest, CommitCandidateSuggestion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session, *mobile_request_);

  Segments segments_mo;
  {
    Segment* segment;
    segment = segments_mo.add_segment();
    segment->set_key("MO");
    AddCandidate("MOCHA", "MOCHA", segment);
    AddCandidate("MOZUKU", "MOZUKU", segment);
  }

  commands::Command command;
  SendKey("M", &session, &command);
  command.Clear();
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(segments_mo), Return(true)));
  SendKey("O", &session, &command);
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
  EXPECT_EQ(command.output().candidate_window().candidate(0).value(), "MOCHA");

  EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
      .WillOnce(DoAll(SetArgPointee<0>(segments_mo), Return(true)));
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(SetArgPointee<1>(Segments()));
  SetSendCommandCommand(commands::SessionCommand::SUBMIT_CANDIDATE, &command);
  command.mutable_input()->mutable_command()->set_id(1);
  session.SendCommand(&command);
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT_AND_KEY("MOZUKU", "MOZUKU", command);
  EXPECT_FALSE(command.output().has_preedit());
  // Zero query suggestion fills the candidates.
  EXPECT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().preedit().cursor(), 0);
}

bool FindCandidateID(const commands::CandidateWindow& candidate_window,
                     const absl::string_view value, int* id) {
  CHECK(id);
  for (size_t i = 0; i < candidate_window.candidate_size(); ++i) {
    const commands::CandidateWindow::Candidate& candidate =
        candidate_window.candidate(i);
    if (candidate.value() == value) {
      *id = candidate.id();
      return true;
    }
  }
  return false;
}

void FindCandidateIDs(const commands::CandidateWindow& candidate_window,
                      const absl::string_view value, std::vector<int>* ids) {
  CHECK(ids);
  ids->clear();
  for (size_t i = 0; i < candidate_window.candidate_size(); ++i) {
    const commands::CandidateWindow::Candidate& candidate =
        candidate_window.candidate(i);
    if (candidate.value() == value) {
      ids->push_back(candidate.id());
    }
  }
}

TEST_F(SessionTest, CommitCandidateT13N) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session, *mobile_request_);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("tok");
  AddCandidate("tok", "tok", segment);
  AddMetaCandidate("tok", "tok", segment);
  AddMetaCandidate("tok", "TOK", segment);
  AddMetaCandidate("tok", "Tok", segment);
  EXPECT_EQ(segment->candidate(-1).value, "tok");
  EXPECT_EQ(segment->candidate(-2).value, "TOK");
  EXPECT_EQ(segment->candidate(-3).value, "Tok");

  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));

  commands::Command command;
  SendKey("k", &session, &command);
  ASSERT_TRUE(command.output().has_candidate_window());
  int id = 0;
#if defined(__APPLE__)
  // meta candidates are in cascading window
  EXPECT_FALSE(
      FindCandidateID(command.output().candidate_window(), "TOK", &id));
#else   // __APPLE__
  EXPECT_TRUE(FindCandidateID(command.output().candidate_window(), "TOK", &id));
  EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
      .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(SetArgPointee<1>(Segments()));
  SetSendCommandCommand(commands::SessionCommand::SUBMIT_CANDIDATE, &command);
  command.mutable_input()->mutable_command()->set_id(id);
  session.SendCommand(&command);
  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT("TOK", command);
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_EQ(command.output().preedit().cursor(), 0);
#endif  // __APPLE__
}

TEST_F(SessionTest, RequestConvertReverse) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  EXPECT_TRUE(session.RequestConvertReverse(&command));
  EXPECT_FALSE(command.output().has_result());
  EXPECT_FALSE(command.output().has_deletion_range());
  EXPECT_TRUE(command.output().has_callback());
  EXPECT_TRUE(command.output().callback().has_session_command());
  EXPECT_EQ(command.output().callback().session_command().type(),
            commands::SessionCommand::CONVERT_REVERSE);
}

TEST_F(SessionTest, ConvertReverseFails) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  constexpr absl::string_view kKanjiContainsNewline = "改行\n禁止";
  commands::Command command;
  SetupCommandForReverseConversion(kKanjiContainsNewline,
                                   command.mutable_input());

  EXPECT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_candidate_window());
}

TEST_F(SessionTest, ConvertReverse) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  constexpr absl::string_view kKanjiAiueo = "阿伊宇江於";
  commands::Command command;
  SetupCommandForReverseConversion(kKanjiAiueo, command.mutable_input());
  SetupMockForReverseConversion(kKanjiAiueo, "あいうえお", converter.get());

  EXPECT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().preedit().segment(0).value(), kKanjiAiueo);
  EXPECT_EQ(command.output().all_candidate_words().candidates(0).value(),
            kKanjiAiueo);
  EXPECT_TRUE(command.output().has_candidate_window());
  EXPECT_GT(command.output().candidate_window().candidate_size(), 0);
}

TEST_F(SessionTest, ConvertReverseTypesRomajiReadingAsKeys) {
  // Letters typed in the alphabet mode have no reading in the dictionary and
  // come back from the reverse conversion as they are. They are read as
  // romaji, as typing them in the kana mode would: a lone vowel and "n"
  // become kana too.
  constexpr std::pair<absl::string_view, absl::string_view> kCases[] = {
      {"arigatou", "ありがとう"}, {"nihongo", "にほんご"},
      {"toukyou", "とうきょう"},   {"henkan", "へんかん"},
      {"konnnichiha", "こんにちは"}, {"Nihongo", "にほんご"},
      {"ra-men", "らーめん"},
  };
  for (const auto& [text, reading] : kCases) {
    SCOPED_TRACE(text);
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);
    Session session(engine);
    InitSessionToPrecomposition(&session);

    Segments reverse_segments;
    Segment* segment = reverse_segments.add_segment();
    segment->set_key(text);
    converter::Candidate* candidate = segment->add_candidate();
    candidate->key = text;
    candidate->value = text;
    EXPECT_CALL(*converter, StartReverseConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<0>(reverse_segments), Return(true)));
    std::string query;
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce([&](const ConversionRequest& request, Segments* segments) {
          query = request.composer().GetQueryForConversion();
          Segment* converted = segments->add_segment();
          converted->set_key(query);
          converter::Candidate* c = converted->add_candidate();
          c->key = query;
          c->value = "漢字";
          return true;
        });

    commands::Command command;
    SetupCommandForReverseConversion(text, command.mutable_input());
    EXPECT_TRUE(session.SendCommand(&command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_EQ(query, reading);
    EXPECT_EQ(GetComposition(command), "漢字");

    // Escape twice gives back the letters as they were.
    SendKey("ESC", &session, &command);
    SendKey("ESC", &session, &command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_RESULT_AND_KEY(text, text, command);
  }
}

TEST_F(SessionTest, ConvertReverseKeepsReadingWithOtherCharacters) {
  // Only a reading of letters (and "-") is read as romaji. A kana reading,
  // or letters mixed with digits, go into the composition as they are.
  constexpr std::pair<absl::string_view, absl::string_view> kCases[] = {
      {"阿伊宇江於", "あいうえお"},
      {"abc123", "abc123"},
  };
  for (const auto& [text, reading] : kCases) {
    SCOPED_TRACE(text);
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);
    Session session(engine);
    InitSessionToPrecomposition(&session);
    SetupMockForReverseConversion(text, reading, converter.get());

    commands::Command command;
    SetupCommandForReverseConversion(text, command.mutable_input());
    EXPECT_TRUE(session.SendCommand(&command));
    EXPECT_EQ(session.context().composer().GetQueryForConversion(), reading);
  }
}

TEST_F(SessionTest, ConvertReverseDoesNotReadLettersAsRomajiInKanaInput) {
  // With kana input the keys are not romaji, so letters are not read as such.
  config::Config config;
  config.set_preedit_method(config::Config::KANA);
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  session.SetConfig(config);
  InitSessionToPrecomposition(&session);
  SetupMockForReverseConversion("arigatou", "arigatou", converter.get());

  commands::Command command;
  SetupCommandForReverseConversion("arigatou", command.mutable_input());
  EXPECT_TRUE(session.SendCommand(&command));
  EXPECT_NE(session.context().composer().GetQueryForConversion(),
            "ありがとう");
}

TEST_F(SessionTest, EscapeFromConvertReverse) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  constexpr absl::string_view kKanjiAiueo = "阿伊宇江於";

  commands::Command command;
  SetupCommandForReverseConversion(kKanjiAiueo, command.mutable_input());
  SetupMockForReverseConversion(kKanjiAiueo, "あいうえお", converter.get());

  EXPECT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(GetComposition(command), kKanjiAiueo);

  SendKey("ESC", &session, &command);

  // KANJI should be converted into HIRAGANA in pre-edit state.
  EXPECT_SINGLE_SEGMENT("あいうえお", command);

  SendKey("ESC", &session, &command);

  // Fixed KANJI should be output
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_RESULT(kKanjiAiueo, command);
}

TEST_F(SessionTest, SecondEscapeFromConvertReverse) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  constexpr absl::string_view kKanjiAiueo = "阿伊宇江於";
  commands::Command command;
  SetupCommandForReverseConversion(kKanjiAiueo, command.mutable_input());
  SetupMockForReverseConversion(kKanjiAiueo, "あいうえお", converter.get());

  EXPECT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(GetComposition(command), kKanjiAiueo);

  SendKey("ESC", &session, &command);
  SendKey("ESC", &session, &command);

  EXPECT_FALSE(command.output().has_preedit());
  // When a reverse conversion is canceled, the converter sets the
  // original text into |command.output().result().key()|.
  EXPECT_RESULT_AND_KEY(kKanjiAiueo, kKanjiAiueo, command);

  SendKey("a", &session, &command);
  EXPECT_EQ(GetComposition(command), "あ");

  SendKey("ESC", &session, &command);
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());
}

TEST_F(SessionTest, SecondEscapeFromConvertReverseIssue5687022) {
  // This is a unittest against http://b/5687022
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  constexpr absl::string_view kInput = "abcde";
  constexpr absl::string_view kReading = "abcde";

  commands::Command command;
  SetupCommandForReverseConversion(kInput, command.mutable_input());
  SetupMockForReverseConversion(kInput, kReading, converter.get());

  EXPECT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(GetComposition(command), kInput);

  SendKey("ESC", &session, &command);
  SendKey("ESC", &session, &command);

  EXPECT_FALSE(command.output().has_preedit());
  // When a reverse conversion is canceled, the converter sets the
  // original text into |result().key()|.
  EXPECT_RESULT_AND_KEY(kInput, kInput, command);
}

TEST_F(SessionTest, SecondEscapeFromConvertReverseKeepsOriginalText) {
  // Second escape from ConvertReverse should restore the original text
  // without any text normalization even if the input text contains any
  // special characters which Mozc usually do normalization.
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  constexpr absl::string_view kInput = "ゔ";

  commands::Command command;
  SetupCommandForReverseConversion(kInput, command.mutable_input());
  SetupMockForReverseConversion(kInput, kInput, converter.get());

  EXPECT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(GetComposition(command), kInput);

  SendKey("ESC", &session, &command);
  SendKey("ESC", &session, &command);

  EXPECT_FALSE(command.output().has_preedit());

  // When a reverse conversion is canceled, the converter sets the
  // original text into |result().key()|.
  EXPECT_RESULT_AND_KEY(kInput, kInput, command);
}

TEST_F(SessionTest, EscapeFromCompositionAfterConvertReverse) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  constexpr absl::string_view kKanjiAiueo = "阿伊宇江於";

  commands::Command command;
  SetupCommandForReverseConversion(kKanjiAiueo, command.mutable_input());
  SetupMockForReverseConversion(kKanjiAiueo, "あいうえお", converter.get());

  // Conversion Reverse
  EXPECT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(GetComposition(command), kKanjiAiueo);

  session.Commit(&command);

  EXPECT_RESULT(kKanjiAiueo, command);

  // Escape in composition state
  SendKey("a", &session, &command);
  EXPECT_EQ(GetComposition(command), "あ");

  SendKey("ESC", &session, &command);
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_result());
}

TEST_F(SessionTest, ConvertReverseFromOffState) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  const std::string kanji_aiueo = "阿伊宇江於";

  // IMEOff
  commands::Command command;
  SendSpecialKey(commands::KeyEvent::OFF, &session, &command);

  SetupCommandForReverseConversion(kanji_aiueo, command.mutable_input());
  SetupMockForReverseConversion(kanji_aiueo, "あいうえお", converter.get());
  EXPECT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().consumed());
}

TEST_F(SessionTest, DCHECKFailureAfterConvertReverse) {
  // This is a unittest against http://b/5145295.
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  SetupCommandForReverseConversion("あいうえお", command.mutable_input());
  SetupMockForReverseConversion("あいうえお", "あいうえお", converter.get());
  EXPECT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().preedit().segment(0).value(), "あいうえお");
  EXPECT_EQ(command.output().all_candidate_words().candidates(0).value(),
            "あいうえお");
  EXPECT_TRUE(command.output().has_candidate_window());
  EXPECT_GT(command.output().candidate_window().candidate_size(), 0);

  SendKey("ESC", &session, &command);
  SendKey("a", &session, &command);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "あいうえおあ");
  EXPECT_FALSE(command.output().has_result());
}

TEST_F(SessionTest, LaunchTool) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);

  {
    commands::Command command;
    EXPECT_TRUE(session.LaunchConfigDialog(&command));
    EXPECT_EQ(command.output().launch_tool_mode(),
              commands::Output::CONFIG_DIALOG);
    EXPECT_TRUE(command.output().consumed());
  }

  {
    commands::Command command;
    EXPECT_TRUE(session.LaunchDictionaryTool(&command));
    EXPECT_EQ(command.output().launch_tool_mode(),
              commands::Output::DICTIONARY_TOOL);
    EXPECT_TRUE(command.output().consumed());
  }

  {
    commands::Command command;
    EXPECT_TRUE(session.LaunchWordRegisterDialog(&command));
    EXPECT_EQ(command.output().launch_tool_mode(),
              commands::Output::WORD_REGISTER_DIALOG);
    EXPECT_TRUE(command.output().consumed());
  }
}

TEST_F(SessionTest, NotZeroQuerySuggest) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  // Disable zero query suggest.
  commands::Request request;
  request.set_zero_query_suggestion(false);
  session.SetRequest(request);

  // Type "google".
  commands::Command command;
  InsertCharacterChars("google", &session, &command);
  EXPECT_EQ(GetComposition(command), "google");

  // Set up a mock suggestion result.
  Segments segments;
  Segment* segment;
  segment = segments.add_segment();
  segment->set_key("");
  segment->add_candidate()->value = "search";
  segment->add_candidate()->value = "input";

  // Commit composition and zero query suggest should not be invoked.
  EXPECT_CALL(*converter, StartPrediction(_, _)).Times(0);
  command.Clear();
  session.Commit(&command);
  EXPECT_EQ(command.output().result().value(), "google");
  EXPECT_EQ(GetComposition(command), "");
  EXPECT_FALSE(command.output().has_candidate_window());

  const ImeContext& context = session.context();
  EXPECT_EQ(context.state(), ImeContext::PRECOMPOSITION);
}

TEST_F(SessionTest, ZeroQuerySuggest) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  {  // Commit
    Session session(engine);
    commands::Request request;
    SetupZeroQuerySuggestionReady(true, &session, &request, converter.get());

    commands::Command command;
    session.Commit(&command);
    EXPECT_EQ(command.output().result().value(), "GOOGLE");
    EXPECT_EQ(GetComposition(command), "");
    EXPECT_TRUE(command.output().has_candidate_window());
    EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
    EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
              "search");
    EXPECT_EQ(command.output().candidate_window().candidate(1).value(),
              "input");
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
    Mock::VerifyAndClearExpectations(converter.get());
  }

  {  // CommitSegment
    Session session(engine);
    commands::Request request;
    SetupZeroQuerySuggestionReady(true, &session, &request, converter.get());

    commands::Command command;
    session.CommitSegment(&command);
    EXPECT_EQ(command.output().result().value(), "GOOGLE");
    EXPECT_EQ(GetComposition(command), "");
    EXPECT_TRUE(command.output().has_candidate_window());
    EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
    EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
              "search");
    EXPECT_EQ(command.output().candidate_window().candidate(1).value(),
              "input");
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
    Mock::VerifyAndClearExpectations(converter.get());
  }

  {  // CommitCandidate
    Session session(engine);
    commands::Request request;
    SetupZeroQuerySuggestionReady(true, &session, &request, converter.get());

    commands::Command command;
    SetSendCommandCommand(commands::SessionCommand::SUBMIT_CANDIDATE, &command);
    command.mutable_input()->mutable_command()->set_id(0);
    session.SendCommand(&command);

    EXPECT_EQ(command.output().result().value(), "GOOGLE");
    EXPECT_EQ(GetComposition(command), "");
    EXPECT_TRUE(command.output().has_candidate_window());
    EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
    EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
              "search");
    EXPECT_EQ(command.output().candidate_window().candidate(1).value(),
              "input");
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
    Mock::VerifyAndClearExpectations(converter.get());
  }

  {  // CommitFirstSuggestion
    Session session(engine);
    InitSessionToPrecomposition(&session);

    // Enable zero query suggest.
    commands::Request request;
    request.set_zero_query_suggestion(true);
    session.SetRequest(request);

    // Type "g".
    commands::Command command;
    InsertCharacterChars("g", &session, &command);

    {
      // Set up a mock conversion result.
      Segments segments;
      Segment* segment;
      segment = segments.add_segment();
      segment->set_key("");
      segment->add_candidate()->value = "google";
      EXPECT_CALL(*converter, StartPrediction(_, _))
          .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    }

    command.Clear();
    InsertCharacterChars("o", &session, &command);

    {
      // Set up a mock suggestion result.
      Segments segments;
      Segment* segment;
      segment = segments.add_segment();
      segment->set_key("");
      segment->add_candidate()->value = "search";
      segment->add_candidate()->value = "input";
      EXPECT_CALL(*converter, StartPrediction(_, _))
          .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    }

    // The backend commit must succeed before issuing zero-query suggestions.
    EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _))
        .WillOnce(Return(true));
    EXPECT_CALL(*converter, FinishConversion(_, _))
        .WillOnce(SetArgPointee<1>(Segments()));
    command.Clear();
    session.CommitFirstSuggestion(&command);
    EXPECT_EQ(command.output().result().value(), "google");
    EXPECT_EQ(GetComposition(command), "");
    EXPECT_TRUE(command.output().has_candidate_window());
    EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
    EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
              "search");
    EXPECT_EQ(command.output().candidate_window().candidate(1).value(),
              "input");
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  }
}

TEST_F(SessionTest, CommandsAfterZeroQuerySuggest) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  {  // Cancel command should close the candidate window.
    Session session(engine);
    commands::Request request;
    commands::Command command;
    SetupZeroQuerySuggestion(&session, &request, &command, converter.get());

    command.Clear();
    session.EditCancel(&command);
    EXPECT_TRUE(command.output().consumed());
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_FALSE(command.output().has_result());
    EXPECT_EQ(GetComposition(command), "");
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  }

  {  // PredictAndConvert should select the first candidate.
    Session session(engine);
    commands::Request request;
    commands::Command command;
    SetupZeroQuerySuggestion(&session, &request, &command, converter.get());

    command.Clear();
    session.PredictAndConvert(&command);
    EXPECT_TRUE(command.output().consumed());
    EXPECT_FALSE(command.output().has_result());
    // "search" is the first suggest candidate.
    EXPECT_PREEDIT("search", command);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  }

  {  // CommitFirstSuggestion should insert the first candidate.
    Session session(engine);
    commands::Request request;
    commands::Command command;
    SetupZeroQuerySuggestion(&session, &request, &command, converter.get());

    command.Clear();
    // A zero-query suggestion is committed through the same backend contract.
    EXPECT_CALL(*converter, CommitSegmentValue(_, 0, _))
        .WillOnce(Return(true));
    EXPECT_CALL(*converter, FinishConversion(_, _))
        .WillRepeatedly(SetArgPointee<1>(Segments()));
    session.CommitFirstSuggestion(&command);
    EXPECT_TRUE(command.output().consumed());
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_EQ(GetComposition(command), "");
    // "search" is the first suggest candidate.
    EXPECT_RESULT("search", command);
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);

    // This test reuses the MockConverter for subsequent independent cases.
    // Verify and retire this case's one-shot CommitSegmentValue expectation.
    EXPECT_TRUE(Mock::VerifyAndClearExpectations(converter.get()));
  }

  {  // Space should be inserted directly.
    Session session(engine);
    commands::Request request;
    commands::Command command;
    SetupZeroQuerySuggestion(&session, &request, &command, converter.get());

    SendKey("Space", &session, &command);
    EXPECT_TRUE(command.output().consumed());
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_EQ(GetComposition(command), "");
    EXPECT_RESULT("　", command);  // Full-width space
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  }

  {  // 'a' should be inserted in the composition.
    Session session(engine);
    commands::Request request;
    commands::Command command;
    SetupZeroQuerySuggestion(&session, &request, &command, converter.get());
    EXPECT_EQ(command.output().mode(), commands::HIRAGANA);

    SendKey("a", &session, &command);
    EXPECT_TRUE(command.output().consumed());
    EXPECT_FALSE(command.output().has_result());
    EXPECT_EQ(command.output().mode(), commands::HIRAGANA);
    EXPECT_PREEDIT("あ", command);
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  }

  {  // Enter should be inserted directly.
    Session session(engine);
    commands::Request request;
    commands::Command command;
    SetupZeroQuerySuggestion(&session, &request, &command, converter.get());

    SendKey("Enter", &session, &command);
    EXPECT_FALSE(command.output().consumed());
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_FALSE(command.output().has_result());
    EXPECT_EQ(GetComposition(command), "");
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  }

  {  // Right should be inserted directly.
    Session session(engine);
    commands::Request request;
    commands::Command command;
    SetupZeroQuerySuggestion(&session, &request, &command, converter.get());

    SendKey("Right", &session, &command);
    EXPECT_FALSE(command.output().consumed());
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_FALSE(command.output().has_result());
    EXPECT_EQ(GetComposition(command), "");
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  }

  {  // SelectCnadidate command should work with zero query suggestion.
    Session session(engine);
    commands::Request request;
    commands::Command command;
    SetupZeroQuerySuggestion(&session, &request, &command, converter.get());

    // Send SELECT_CANDIDATE command.
    const int first_id = command.output().candidate_window().candidate(0).id();
    SetSendCommandCommand(commands::SessionCommand::SELECT_CANDIDATE, &command);
    command.mutable_input()->mutable_command()->set_id(first_id);
    EXPECT_TRUE(session.SendCommand(&command));

    EXPECT_TRUE(command.output().consumed());
    EXPECT_FALSE(command.output().has_result());
    // "search" is the first suggest candidate.
    EXPECT_PREEDIT("search", command);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  }
}

TEST_F(SessionTest, Issue4437420) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  commands::Request request;
  // Creates overriding config.
  config::Config overriding_config;
  overriding_config.set_session_keymap(config::Config::MOBILE);
  // Change to 12keys-halfascii mode.
  SwitchCompositionMode(commands::HALF_ASCII, &session);

  command.Clear();
  request.set_special_romanji_table(
      commands::Request::TWELVE_KEYS_TO_HALFWIDTHASCII);
  session.SetRequest(request);
  auto table = std::make_shared<composer::Table>();
  table->InitializeWithRequestAndConfig(request,
                                        config::ConfigHandler::DefaultConfig());
  session.SetTable(table);
  // Type "2*" to produce "A".
  SetSendKeyCommand("2", &command);
  *command.mutable_input()->mutable_config() = overriding_config;
  session.SendKey(&command);
  SetSendKeyCommand("*", &command);
  *command.mutable_input()->mutable_config() = overriding_config;
  session.SendKey(&command);
  EXPECT_EQ(GetComposition(command), "A");

  // Change to 12keys-halfascii mode.
  SwitchCompositionMode(commands::HALF_ASCII, &session);

  command.Clear();
  request.set_special_romanji_table(
      commands::Request::TWELVE_KEYS_TO_HALFWIDTHASCII);
  session.SetRequest(request);
  table = std::make_shared<composer::Table>();
  table->InitializeWithRequestAndConfig(request,
                                        config::ConfigHandler::DefaultConfig());
  session.SetTable(table);
  // Type "2" to produce "Aa".
  SetSendKeyCommand("2", &command);
  *command.mutable_input()->mutable_config() = overriding_config;
  session.SendKey(&command);
  EXPECT_EQ(GetComposition(command), "Aa");
  command.Clear();
}

// If undo context is empty, key event for UNDO should be echoed back. b/5553298
TEST_F(SessionTest, Issue5553298) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  // Undo requires capability DELETE_PRECEDING_TEXT.
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);

  commands::Command command;
  session.ResetContext(&command);

  SetSendKeyCommand("Ctrl Backspace", &command);
  command.mutable_input()->mutable_config()->set_session_keymap(
      config::Config::MSIME);
  session.TestSendKey(&command);
  EXPECT_FALSE(command.output().consumed());

  SetSendKeyCommand("Ctrl Backspace", &command);
  command.mutable_input()->mutable_config()->set_session_keymap(
      config::Config::MSIME);
  session.SendKey(&command);
  EXPECT_FALSE(command.output().consumed());
}

TEST_F(SessionTest, UndoKeyAction) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  commands::Command command;
  commands::Request request;
  // Creates overriding config.
  config::Config overriding_config;
  overriding_config.set_session_keymap(config::Config::MOBILE);
  // Test in half width ascii mode.
  {
    Session session(engine);
    InitSessionToPrecomposition(&session);

    // Change to 12keys-halfascii mode.
    SwitchCompositionMode(commands::HALF_ASCII, &session);

    command.Clear();
    request.set_special_romanji_table(
        commands::Request::TWELVE_KEYS_TO_HALFWIDTHASCII);
    session.SetRequest(request);
    auto table = std::make_shared<composer::Table>();
    table->InitializeWithRequestAndConfig(
        request, config::ConfigHandler::DefaultConfig());
    session.SetTable(table);

    // Type "2" to produce "a".
    SetSendKeyCommand("2", &command);
    *command.mutable_input()->mutable_config() = overriding_config;
    session.SendKey(&command);
    EXPECT_EQ(GetComposition(command), "a");

    // Type "2" again to produce "b".
    SetSendKeyCommand("2", &command);
    *command.mutable_input()->mutable_config() = overriding_config;
    session.SendKey(&command);
    EXPECT_EQ(GetComposition(command), "b");

    // Push UNDO key to reproduce "a".
    SetSendCommandCommand(commands::SessionCommand::UNDO_OR_REWIND, &command);
    *command.mutable_input()->mutable_config() = overriding_config;
    session.SendCommand(&command);
    EXPECT_EQ(GetComposition(command), "a");
    EXPECT_TRUE(command.output().consumed());

    // Push UNDO key again to produce "2".
    SetSendCommandCommand(commands::SessionCommand::UNDO_OR_REWIND, &command);
    *command.mutable_input()->mutable_config() = overriding_config;
    session.SendCommand(&command);
    EXPECT_EQ(GetComposition(command), "2");
    EXPECT_TRUE(command.output().consumed());
    command.Clear();
  }

  // Test in Hiaragana-mode.
  {
    Session session(engine);
    InitSessionToPrecomposition(&session);

    // Change to 12keys-Hiragana mode.
    SwitchCompositionMode(commands::HIRAGANA, &session);

    command.Clear();
    request.set_special_romanji_table(
        commands::Request::TWELVE_KEYS_TO_HIRAGANA);
    session.SetRequest(request);
    auto table = std::make_shared<composer::Table>();
    table->InitializeWithRequestAndConfig(
        request, config::ConfigHandler::DefaultConfig());
    session.SetTable(table);
    // Type "33{<}{<}" to produce "さ"->"し"->"さ"->"そ".
    SetSendKeyCommand("3", &command);
    *command.mutable_input()->mutable_config() = overriding_config;
    session.SendKey(&command);
    EXPECT_EQ(GetComposition(command), "さ");

    SetSendKeyCommand("3", &command);
    *command.mutable_input()->mutable_config() = overriding_config;
    session.SendKey(&command);
    EXPECT_EQ(GetComposition(command), "し");

    SetSendCommandCommand(commands::SessionCommand::UNDO_OR_REWIND, &command);
    *command.mutable_input()->mutable_config() = overriding_config;
    session.SendCommand(&command);
    EXPECT_EQ(GetComposition(command), "さ");
    EXPECT_TRUE(command.output().consumed());
    command.Clear();

    SetSendCommandCommand(commands::SessionCommand::UNDO_OR_REWIND, &command);
    *command.mutable_input()->mutable_config() = overriding_config;
    session.SendCommand(&command);
    EXPECT_EQ(GetComposition(command), "そ");
    EXPECT_TRUE(command.output().consumed());
    command.Clear();
  }

  // Test to do nothing for voiced sounds.
  {
    Session session(engine);
    InitSessionToPrecomposition(&session);

    // Change to 12keys-Hiragana mode.
    SwitchCompositionMode(commands::HIRAGANA, &session);

    command.Clear();
    request.set_special_romanji_table(
        commands::Request::TWELVE_KEYS_TO_HIRAGANA);
    session.SetRequest(request);
    auto table = std::make_shared<composer::Table>();
    table->InitializeWithRequestAndConfig(
        request, config::ConfigHandler::DefaultConfig());
    session.SetTable(table);
    // Type "3*{<}*{<}", and composition should change
    // "さ"->"ざ"->(No change)->"さ"->(No change).
    SetSendKeyCommand("3", &command);
    *command.mutable_input()->mutable_config() = overriding_config;
    session.SendKey(&command);
    EXPECT_EQ(GetComposition(command), "さ");

    SetSendKeyCommand("*", &command);
    *command.mutable_input()->mutable_config() = overriding_config;
    session.SendKey(&command);
    EXPECT_EQ(GetComposition(command), "ざ");

    SetSendCommandCommand(commands::SessionCommand::UNDO_OR_REWIND, &command);
    *command.mutable_input()->mutable_config() = overriding_config;
    session.SendCommand(&command);
    EXPECT_EQ(GetComposition(command), "ざ");
    EXPECT_TRUE(command.output().consumed());

    SetSendKeyCommand("*", &command);
    *command.mutable_input()->mutable_config() = overriding_config;
    session.SendKey(&command);
    EXPECT_EQ(GetComposition(command), "さ");
    command.Clear();

    SetSendCommandCommand(commands::SessionCommand::UNDO_OR_REWIND, &command);
    *command.mutable_input()->mutable_config() = overriding_config;
    session.SendCommand(&command);
    EXPECT_EQ(GetComposition(command), "さ");
    EXPECT_TRUE(command.output().consumed());
    command.Clear();
  }

  // Test to make nothing newly in preedit for empty composition.
  {
    Session session(engine);
    InitSessionToPrecomposition(&session);

    // Change to 12keys-Hiragana mode.
    SwitchCompositionMode(commands::HIRAGANA, &session);

    command.Clear();
    request.set_special_romanji_table(
        commands::Request::TWELVE_KEYS_TO_HIRAGANA);
    session.SetRequest(request);
    auto table = std::make_shared<composer::Table>();
    table->InitializeWithRequestAndConfig(
        request, config::ConfigHandler::DefaultConfig());
    session.SetTable(table);
    // Type "{<}" and do nothing
    SetSendCommandCommand(commands::SessionCommand::UNDO_OR_REWIND, &command);
    *command.mutable_input()->mutable_config() = overriding_config;
    session.SendCommand(&command);

    EXPECT_FALSE(command.output().has_preedit());

    command.Clear();
  }

  // Test of acting as UNDO key. Almost same as the first section in Undo test.
  {
    Session session(engine);
    InitSessionToPrecomposition(&session);

    commands::Capability capability;
    capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
    session.set_client_capability(capability);

    Segments segments;
    InsertCharacterChars("aiueo", &session, &command);
    SetAiueo(&segments);
    converter::Candidate* candidate;
    candidate = segments.mutable_segment(0)->add_candidate();
    candidate->value = "aiueo";
    candidate = segments.mutable_segment(0)->add_candidate();
    candidate->value = "AIUEO";

    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
    command.Clear();
    session.Convert(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_PREEDIT("あいうえお", command);

    EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
        .WillOnce(DoAll(SetArgPointee<0>(segments), Return(true)));
    command.Clear();
    session.Commit(&command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_RESULT("あいうえお", command);

    command.Clear();
    SetSendCommandCommand(commands::SessionCommand::UNDO_OR_REWIND, &command);
    *command.mutable_input()->mutable_config() = overriding_config;
    session.SendCommand(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_TRUE(command.output().has_deletion_range());
    EXPECT_EQ(command.output().deletion_range().offset(), -5);
    EXPECT_EQ(command.output().deletion_range().length(), 5);
    EXPECT_PREEDIT("あいうえお", command);
    EXPECT_TRUE(command.output().consumed());

    // Undo twice - do nothing and don't cosume the input.
    command.Clear();
    SetSendCommandCommand(commands::SessionCommand::UNDO_OR_REWIND, &command);
    session.SendCommand(&command);
    EXPECT_FALSE(command.output().has_result());
    EXPECT_FALSE(command.output().has_deletion_range());
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_FALSE(command.output().consumed());
  }

  // Do not UNDO even if UNDO stack is not empty if it is in COMPOSITE state.
  {
    Session session(engine);
    InitSessionToPrecomposition(&session);

    // Change to 12keys-Hiragana mode.
    SwitchCompositionMode(commands::HIRAGANA, &session);

    command.Clear();
    request.set_special_romanji_table(
        commands::Request::TWELVE_KEYS_TO_HIRAGANA);
    session.SetRequest(request);
    auto table = std::make_shared<composer::Table>();
    table->InitializeWithRequestAndConfig(
        request, config::ConfigHandler::DefaultConfig());
    session.SetTable(table);

    // commit "あ" to push UNDO stack
    SetSendKeyCommand("1", &command);
    *command.mutable_input()->mutable_config() = overriding_config;
    session.SendKey(&command);
    EXPECT_EQ(GetComposition(command), "あ");
    command.Clear();

    session.Commit(&command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_RESULT("あ", command);

    // Produce "か" in composition.
    SetSendKeyCommand("2", &command);
    *command.mutable_input()->mutable_config() = overriding_config;
    session.SendKey(&command);
    EXPECT_EQ(GetComposition(command), "か");
    EXPECT_TRUE(command.output().consumed());
    command.Clear();

    // Send UNDO_OR_REWIND key, then get "こ" in composition
    SetSendCommandCommand(commands::SessionCommand::UNDO_OR_REWIND, &command);
    *command.mutable_input()->mutable_config() = overriding_config;
    session.SendCommand(&command);
    EXPECT_PREEDIT("こ", command);
    EXPECT_TRUE(command.output().consumed());
    command.Clear();
  }
}

TEST_F(SessionTest, DedupAfterUndo) {
  commands::Command command;
  {
    Session session(*mock_data_engine_);
    InitSessionToPrecomposition(&session, *mobile_request_);

    // Undo requires capability DELETE_PRECEDING_TEXT.
    commands::Capability capability;
    capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
    session.set_client_capability(capability);

    SwitchCompositionMode(commands::HIRAGANA, &session);

    commands::Request request(*mobile_request_);
    request.set_special_romanji_table(
        commands::Request::TWELVE_KEYS_TO_HIRAGANA);
    session.SetRequest(request);

    auto table = std::make_shared<composer::Table>();
    table->InitializeWithRequestAndConfig(
        request, config::ConfigHandler::DefaultConfig());
    session.SetTable(table);

    // Type "!" to produce "！".
    SetSendKeyCommand("!", &command);
    session.SendKey(&command);
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
    EXPECT_EQ(GetComposition(command), "！");

    ASSERT_TRUE(command.output().has_candidate_window());

    std::vector<int> ids;
    FindCandidateIDs(command.output().candidate_window(), "！", &ids);
    EXPECT_GE(1, ids.size());

    FindCandidateIDs(command.output().candidate_window(), "!", &ids);
    EXPECT_GE(1, ids.size());

    const int candidate_size_before_undo =
        command.output().candidate_window().candidate_size();

    command.Clear();
    session.CommitFirstSuggestion(&command);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);

    command.Clear();
    session.Undo(&command);
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
    EXPECT_TRUE(command.output().has_deletion_range());
    ASSERT_TRUE(command.output().has_candidate_window());

    FindCandidateIDs(command.output().candidate_window(), "！", &ids);
    EXPECT_GE(1, ids.size());

    FindCandidateIDs(command.output().candidate_window(), "!", &ids);
    EXPECT_GE(1, ids.size());

    EXPECT_EQ(candidate_size_before_undo,
              command.output().candidate_window().candidate_size());
  }
}

TEST_F(SessionTest, MoveCursor) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  InsertCharacterChars("MOZUKU", &session, &command);
  EXPECT_EQ(command.output().preedit().cursor(), 6);
  session.MoveCursorLeft(&command);
  EXPECT_EQ(command.output().preedit().cursor(), 5);
  command.mutable_input()->mutable_command()->set_cursor_position(3);
  session.MoveCursorTo(&command);
  EXPECT_EQ(command.output().preedit().cursor(), 3);
  session.MoveCursorRight(&command);
  EXPECT_EQ(command.output().preedit().cursor(), 4);
}

TEST_F(SessionTest, MoveCursorPrecomposition) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;

  command.mutable_input()->mutable_command()->set_cursor_position(3);
  session.MoveCursorTo(&command);
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().consumed());
}

TEST_F(SessionTest, MoveCursorRightWithCommit) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  commands::Request request;
  request = *mobile_request_;
  request.set_special_romanji_table(
      commands::Request::QWERTY_MOBILE_TO_HALFWIDTHASCII);
  request.set_crossing_edge_behavior(
      commands::Request::COMMIT_WITHOUT_CONSUMING);
  InitSessionToPrecomposition(&session, request);
  commands::Command command;

  InsertCharacterChars("MOZC", &session, &command);
  EXPECT_EQ(command.output().preedit().cursor(), 4);
  command.Clear();
  session.MoveCursorLeft(&command);
  EXPECT_EQ(command.output().preedit().cursor(), 3);
  command.Clear();
  session.MoveCursorRight(&command);
  EXPECT_EQ(command.output().preedit().cursor(), 4);
  command.Clear();
  session.MoveCursorRight(&command);
  EXPECT_FALSE(command.output().consumed());
  ASSERT_TRUE(command.output().has_result());
  EXPECT_EQ(command.output().result().type(), commands::Result::STRING);
  EXPECT_EQ(command.output().result().value(), "MOZC");
  EXPECT_EQ(command.output().result().cursor_offset(), 0);
}

TEST_F(SessionTest, MoveCursorLeftWithCommit) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  commands::Request request;
  request = *mobile_request_;
  request.set_special_romanji_table(
      commands::Request::QWERTY_MOBILE_TO_HALFWIDTHASCII);
  request.set_crossing_edge_behavior(
      commands::Request::COMMIT_WITHOUT_CONSUMING);
  InitSessionToPrecomposition(&session, request);
  commands::Command command;

  InsertCharacterChars("MOZC", &session, &command);
  EXPECT_EQ(command.output().preedit().cursor(), 4);
  command.Clear();
  session.MoveCursorLeft(&command);
  EXPECT_EQ(command.output().preedit().cursor(), 3);
  command.Clear();
  session.MoveCursorLeft(&command);
  EXPECT_EQ(command.output().preedit().cursor(), 2);
  command.Clear();
  session.MoveCursorLeft(&command);
  EXPECT_EQ(command.output().preedit().cursor(), 1);
  command.Clear();
  session.MoveCursorLeft(&command);
  EXPECT_EQ(command.output().preedit().cursor(), 0);
  command.Clear();

  session.MoveCursorLeft(&command);
  EXPECT_FALSE(command.output().consumed());
  ASSERT_TRUE(command.output().has_result());
  EXPECT_EQ(command.output().result().type(), commands::Result::STRING);
  EXPECT_EQ(command.output().result().value(), "MOZC");
  EXPECT_EQ(command.output().result().cursor_offset(), -4);
}

TEST_F(SessionTest, MoveCursorRightWithCommitWithZeroQuerySuggestion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  commands::Request request(*mobile_request_);
  request.set_special_romanji_table(
      commands::Request::QWERTY_MOBILE_TO_HALFWIDTHASCII);
  request.set_crossing_edge_behavior(
      commands::Request::COMMIT_WITHOUT_CONSUMING);
  SetupZeroQuerySuggestionReady(true, &session, &request, converter.get());
  commands::Command command;

  InsertCharacterChars("GOOGLE", &session, &command);
  EXPECT_EQ(command.output().preedit().cursor(), 6);
  command.Clear();

  session.MoveCursorRight(&command);
  EXPECT_FALSE(command.output().consumed());
  ASSERT_TRUE(command.output().has_result());
  EXPECT_EQ(command.output().result().type(), commands::Result::STRING);
  EXPECT_EQ(command.output().result().value(), "GOOGLE");
  EXPECT_EQ(command.output().result().cursor_offset(), 0);
  EXPECT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
}

TEST_F(SessionTest, MoveCursorLeftWithCommitWithZeroQuerySuggestion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  commands::Request request(*mobile_request_);
  request.set_special_romanji_table(
      commands::Request::QWERTY_MOBILE_TO_HALFWIDTHASCII);
  request.set_crossing_edge_behavior(
      commands::Request::COMMIT_WITHOUT_CONSUMING);
  SetupZeroQuerySuggestionReady(true, &session, &request, converter.get());
  commands::Command command;

  InsertCharacterChars("GOOGLE", &session, &command);
  EXPECT_EQ(command.output().preedit().cursor(), 6);
  command.Clear();
  for (int i = 5; i >= 0; --i) {
    session.MoveCursorLeft(&command);
    EXPECT_EQ(command.output().preedit().cursor(), i);
    command.Clear();
  }

  session.MoveCursorLeft(&command);
  EXPECT_FALSE(command.output().consumed());
  ASSERT_TRUE(command.output().has_result());
  EXPECT_EQ(command.output().result().type(), commands::Result::STRING);
  EXPECT_EQ(command.output().result().value(), "GOOGLE");
  EXPECT_EQ(command.output().result().cursor_offset(), -6);
  EXPECT_FALSE(command.output().has_candidate_window());
}

TEST_F(SessionTest, CommitHead) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  auto table = std::make_shared<composer::Table>();
  table->AddRule("mo", "も", "");
  table->AddRule("zu", "ず", "");

  session.get_internal_composer_only_for_unittest()->SetTable(table);

  InitSessionToPrecomposition(&session);
  commands::Command command;

  InsertCharacterChars("moz", &session, &command);
  EXPECT_EQ(GetComposition(command), "もz");
  command.Clear();
  session.CommitHead(1, &command);
  EXPECT_EQ(command.output().result().type(), commands::Result::STRING);
  EXPECT_EQ(command.output().result().value(), "も");
  EXPECT_EQ(GetComposition(command), "z");
  InsertCharacterChars("u", &session, &command);
  EXPECT_EQ(GetComposition(command), "ず");
}

TEST_F(SessionTest, PasswordWithToggleAlphabetInput) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);

  commands::Request request;
  request = *mobile_request_;
  request.set_special_romanji_table(
      commands::Request::TWELVE_KEYS_TO_HALFWIDTHASCII);

  InitSessionToPrecomposition(&session, request);

  // Change to 12keys-halfascii mode.
  SwitchInputFieldType(commands::Context::PASSWORD, &session);
  SwitchCompositionMode(commands::HALF_ASCII, &session);

  commands::Command command;
  SendKey("2", &session, &command);
  EXPECT_EQ(GetComposition(command), "a");
  EXPECT_EQ(command.output().preedit().cursor(), 1);

  SendKey("2", &session, &command);
  EXPECT_EQ(GetComposition(command), "b");
  EXPECT_EQ(command.output().preedit().cursor(), 1);

  // cursor key commits the preedit.
  SendKey("right", &session, &command);
  // "b"
  EXPECT_EQ(command.output().result().type(), commands::Result::STRING);
  EXPECT_EQ(command.output().result().value(), "b");
  EXPECT_EQ(GetComposition(command), "");
  EXPECT_EQ(command.output().preedit().cursor(), 0);

  SendKey("2", &session, &command);
  // "b[a]"
  EXPECT_EQ(command.output().result().type(), commands::Result::NONE);
  EXPECT_EQ(GetComposition(command), "a");
  EXPECT_EQ(command.output().preedit().cursor(), 1);

  SendKey("4", &session, &command);
  // ba[g]
  EXPECT_EQ(command.output().result().type(), commands::Result::STRING);
  EXPECT_EQ(command.output().result().value(), "a");
  EXPECT_EQ(GetComposition(command), "g");
  EXPECT_EQ(command.output().preedit().cursor(), 1);

  // cursor key commits the preedit.
  SendKey("left", &session, &command);
  EXPECT_EQ(command.output().result().type(), commands::Result::STRING);
  EXPECT_EQ(command.output().result().value(), "g");
  EXPECT_EQ(command.output().preedit().segment_size(), 0);
  EXPECT_EQ(command.output().preedit().cursor(), 0);
}

TEST_F(SessionTest, SwitchInputFieldType) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  // initial state is NORMAL
  EXPECT_EQ(session.context().composer().GetInputFieldType(),
            commands::Context::NORMAL);

  {
    SCOPED_TRACE("Switch input field type to PASSWORD");
    SwitchInputFieldType(commands::Context::PASSWORD, &session);
  }
  {
    SCOPED_TRACE("Switch input field type to NORMAL");
    SwitchInputFieldType(commands::Context::NORMAL, &session);
  }
}

TEST_F(SessionTest, CursorKeysInPasswordMode) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);

  commands::Request request;
  request = *mobile_request_;
  request.set_special_romanji_table(commands::Request::DEFAULT_TABLE);
  session.SetRequest(request);

  InitSessionToPrecomposition(&session, request);

  SwitchInputFieldType(commands::Context::PASSWORD, &session);
  SwitchCompositionMode(commands::HALF_ASCII, &session);

  commands::Command command;
  // cursor key commits the preedit without moving system cursor.
  SendKey("m", &session, &command);
  EXPECT_EQ(command.output().result().type(), commands::Result::NONE);
  command.Clear();
  session.MoveCursorLeft(&command);
  EXPECT_EQ(command.output().result().type(), commands::Result::STRING);
  EXPECT_EQ(command.output().result().value(), "m");
  EXPECT_EQ(GetComposition(command), "");
  MOZC_VLOG(0) << command;
  EXPECT_EQ(command.output().preedit().cursor(), 0);
  EXPECT_TRUE(command.output().consumed());

  SendKey("o", &session, &command);
  EXPECT_EQ(command.output().result().type(), commands::Result::NONE);
  command.Clear();
  session.MoveCursorRight(&command);
  EXPECT_EQ(command.output().result().type(), commands::Result::STRING);
  EXPECT_EQ(command.output().result().value(), "o");
  EXPECT_EQ(GetComposition(command), "");
  EXPECT_EQ(command.output().preedit().cursor(), 0);
  EXPECT_TRUE(command.output().consumed());

  SendKey("z", &session, &command);
  EXPECT_EQ(command.output().result().type(), commands::Result::NONE);
  SetSendCommandCommand(commands::SessionCommand::MOVE_CURSOR, &command);
  command.mutable_input()->mutable_command()->set_cursor_position(3);
  session.MoveCursorTo(&command);
  EXPECT_EQ(command.output().result().value(), "z");
  EXPECT_EQ(GetComposition(command), "");
  EXPECT_EQ(command.output().preedit().cursor(), 0);
  EXPECT_TRUE(command.output().consumed());
}

TEST_F(SessionTest, BackKeyCommitsPreeditInPasswordMode) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  commands::Request request;

  request.set_zero_query_suggestion(false);
  request.set_special_romanji_table(commands::Request::DEFAULT_TABLE);
  session.SetRequest(request);

  auto table = std::make_shared<composer::Table>();
  table->InitializeWithRequestAndConfig(request,
                                        config::ConfigHandler::DefaultConfig());
  session.SetTable(table);

  SwitchInputFieldType(commands::Context::PASSWORD, &session);
  SwitchCompositionMode(commands::HALF_ASCII, &session);

  SendKey("m", &session, &command);
  EXPECT_EQ(command.output().result().type(), commands::Result::NONE);
  EXPECT_EQ(GetComposition(command), "m");
  SendKey("esc", &session, &command);
  EXPECT_EQ(command.output().result().type(), commands::Result::STRING);
  EXPECT_EQ(command.output().result().value(), "m");
  EXPECT_EQ(GetComposition(command), "");
  EXPECT_FALSE(command.output().consumed());

  SendKey("o", &session, &command);
  SendKey("z", &session, &command);
  EXPECT_EQ(command.output().result().type(), commands::Result::STRING);
  EXPECT_EQ(command.output().result().value(), "o");
  EXPECT_EQ(GetComposition(command), "z");
  SendKey("esc", &session, &command);
  EXPECT_EQ(command.output().result().type(), commands::Result::STRING);
  EXPECT_EQ(command.output().result().value(), "z");
  EXPECT_EQ(GetComposition(command), "");
  EXPECT_FALSE(command.output().consumed());

  // in normal mode, preedit is cleared without commit.
  SwitchInputFieldType(commands::Context::NORMAL, &session);

  SendKey("m", &session, &command);
  EXPECT_EQ(command.output().result().type(), commands::Result::NONE);
  EXPECT_EQ(GetComposition(command), "m");
  SendKey("esc", &session, &command);
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(command.output().result().type(), commands::Result::NONE);
  EXPECT_FALSE(command.output().has_preedit());
}

TEST_F(SessionTest, EditCancel) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  Segments segments_mo;
  {
    Segment* segment;
    segment = segments_mo.add_segment();
    segment->set_key("MO");
    segment->add_candidate()->value = "MOCHA";
    segment->add_candidate()->value = "MOZUKU";
  }

  {  // Cancel of Suggestion
    commands::Command command;
    SendKey("M", &session, &command);

    EXPECT_CALL(*converter, StartPrediction(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments_mo), Return(true)));
    SendKey("O", &session, &command);
    ASSERT_TRUE(command.output().has_candidate_window());
    EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
    EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
              "MOCHA");

    command.Clear();
    session.EditCancel(&command);
    EXPECT_EQ(GetComposition(command), "");
    EXPECT_EQ(command.output().candidate_window().candidate_size(), 0);
    EXPECT_FALSE(command.output().has_result());
  }

  {  // Cancel of Reverse conversion
    commands::Command command;

    // "[MO]" is a converted string like Kanji.
    // "MO" is an input string like Hiragana.
    SetupCommandForReverseConversion("[MO]", command.mutable_input());
    SetupMockForReverseConversion("[MO]", "MO", converter.get());
    EXPECT_TRUE(session.SendCommand(&command));

    command.Clear();
    EXPECT_CALL(*converter, StartPrediction(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments_mo), Return(true)));
    session.ConvertCancel(&command);
    ASSERT_TRUE(command.output().has_candidate_window());
    EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
    EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
              "MOCHA");

    command.Clear();
    session.EditCancel(&command);
    EXPECT_EQ(GetComposition(command), "");
    EXPECT_EQ(command.output().candidate_window().candidate_size(), 0);
    // test case against b/5566728
    EXPECT_RESULT("[MO]", command);
  }
}

TEST_F(SessionTest, ImeOff) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);

  EXPECT_CALL(*converter, ResetConversion(_));
  InitSessionToPrecomposition(&session);
  commands::Command command;
  session.IMEOff(&command);
}

TEST_F(SessionTest, EditCancelAndIMEOff) {
  config::Config config;
  {
    constexpr absl::string_view kCustomKeymapTable =
        "status\tkey\tcommand\n"
        "Precomposition\thankaku/zenkaku\tCancelAndIMEOff\n"
        "Composition\thankaku/zenkaku\tCancelAndIMEOff\n"
        "Conversion\thankaku/zenkaku\tCancelAndIMEOff\n";
    config.set_session_keymap(config::Config::CUSTOM);
    config.set_custom_keymap_table(kCustomKeymapTable);
  }

  Segments segments_mo;
  {
    Segment* segment;
    segment = segments_mo.add_segment();
    segment->set_key("MO");
    segment->add_candidate()->value = "MOCHA";
    segment->add_candidate()->value = "MOZUKU";
  }

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  {  // Cancel of Precomposition and deactivate IME
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);

    commands::Command command;
    EXPECT_TRUE(TestSendKey("hankaku/zenkaku", &session, &command));
    EXPECT_TRUE(command.output().consumed());

    EXPECT_TRUE(SendKey("hankaku/zenkaku", &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_EQ(GetComposition(command), "");
    EXPECT_EQ(command.output().candidate_window().candidate_size(), 0);
    EXPECT_FALSE(command.output().has_result());
    ASSERT_TRUE(command.output().has_status());
    EXPECT_FALSE(command.output().status().activated());
  }

  {  // Cancel of Composition and deactivate IME
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);

    commands::Command command;
    SendKey("M", &session, &command);

    EXPECT_TRUE(TestSendKey("hankaku/zenkaku", &session, &command));
    EXPECT_TRUE(command.output().consumed());

    EXPECT_TRUE(SendKey("hankaku/zenkaku", &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_EQ(GetComposition(command), "");
    EXPECT_EQ(command.output().candidate_window().candidate_size(), 0);
    EXPECT_FALSE(command.output().has_result());
    ASSERT_TRUE(command.output().has_status());
    EXPECT_FALSE(command.output().status().activated());
  }

  {  // Cancel of Suggestion and deactivate IME
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);

    commands::Command command;
    SendKey("M", &session, &command);

    EXPECT_CALL(*converter, StartPrediction(_, _))
        .WillRepeatedly(DoAll(SetArgPointee<1>(segments_mo), Return(true)));
    SendKey("O", &session, &command);
    ASSERT_TRUE(command.output().has_candidate_window());
    EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
    EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
              "MOCHA");

    EXPECT_TRUE(TestSendKey("hankaku/zenkaku", &session, &command));
    EXPECT_TRUE(command.output().consumed());

    EXPECT_TRUE(SendKey("hankaku/zenkaku", &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_EQ(GetComposition(command), "");
    EXPECT_EQ(command.output().candidate_window().candidate_size(), 0);
    EXPECT_FALSE(command.output().has_result());
    ASSERT_TRUE(command.output().has_status());
    EXPECT_FALSE(command.output().status().activated());
  }

  {  // Cancel of Conversion and deactivate IME
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToConversionWithAiueo(&session, converter.get());

    commands::Command command;
    EXPECT_TRUE(TestSendKey("hankaku/zenkaku", &session, &command));
    EXPECT_TRUE(command.output().consumed());

    EXPECT_TRUE(SendKey("hankaku/zenkaku", &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_EQ(GetComposition(command), "");
    EXPECT_EQ(command.output().candidate_window().candidate_size(), 0);
    EXPECT_FALSE(command.output().has_result());
    ASSERT_TRUE(command.output().has_status());
    EXPECT_FALSE(command.output().status().activated());
  }

  {  // Cancel of Reverse conversion and deactivate IME
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);

    commands::Command command;

    // "[MO]" is a converted string like Kanji.
    // "MO" is an input string like Hiragana.
    SetupCommandForReverseConversion("[MO]", command.mutable_input());
    SetupMockForReverseConversion("[MO]", "MO", converter.get());
    EXPECT_TRUE(session.SendCommand(&command));

    command.Clear();
    EXPECT_CALL(*converter, StartPrediction(_, _))
        .WillRepeatedly(DoAll(SetArgPointee<1>(segments_mo), Return(true)));
    session.ConvertCancel(&command);
    ASSERT_TRUE(command.output().has_candidate_window());
    EXPECT_EQ(command.output().candidate_window().candidate_size(), 2);
    EXPECT_EQ(command.output().candidate_window().candidate(0).value(),
              "MOCHA");

    EXPECT_TRUE(TestSendKey("hankaku/zenkaku", &session, &command));
    EXPECT_TRUE(command.output().consumed());

    EXPECT_TRUE(SendKey("hankaku/zenkaku", &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_EQ(GetComposition(command), "");
    EXPECT_EQ(command.output().candidate_window().candidate_size(), 0);
    EXPECT_RESULT("[MO]", command);
    ASSERT_TRUE(command.output().has_status());
    EXPECT_FALSE(command.output().status().activated());
  }
}

// TODO(matsuzakit): Update the expected result when b/5955618 is fixed.
TEST_F(SessionTest, CancelInPasswordModeIssue5955618) {
  config::Config config;
  {
    constexpr absl::string_view kCustomKeymapTable =
        "status\tkey\tcommand\n"
        "Precomposition\tESC\tCancel\n"
        "Composition\tESC\tCancel\n"
        "Conversion\tESC\tCancel\n";
    config.set_session_keymap(config::Config::CUSTOM);
    config.set_custom_keymap_table(kCustomKeymapTable);
  }
  Segments segments_mo;
  {
    Segment* segment;
    segment = segments_mo.add_segment();
    segment->set_key("MO");
    segment->add_candidate()->value = "MOCHA";
    segment->add_candidate()->value = "MOZUKU";
  }

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  {  // Cancel of Precomposition in password field
     // Basically this is unusual because there is no character to be canceled
     // when Precomposition state.
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);
    SwitchInputFieldType(commands::Context::PASSWORD, &session);

    commands::Command command;
    EXPECT_TRUE(TestSendKey("ESC", &session, &command));
    EXPECT_TRUE(command.output().consumed());  // should be consumed, anyway.

    EXPECT_TRUE(SendKey("ESC", &session, &command));
    // This behavior is the bug of b/5955618.
    // The result of TestSendKey and SendKey should be the same in terms of
    // |consumed()|.
    EXPECT_FALSE(command.output().consumed())
        << "Congrats! b/5955618 seems to be fixed";
  }

  {  // Cancel of Composition in password field
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);
    SwitchInputFieldType(commands::Context::PASSWORD, &session);

    commands::Command command;
    EXPECT_TRUE(TestSendKey("ESC", &session, &command));
    EXPECT_TRUE(command.output().consumed());

    EXPECT_TRUE(SendKey("ESC", &session, &command));
    // This behavior is the bug of b/5955618.
    // The result of TestSendKey and SendKey should be the same in terms of
    // |consumed()|.
    EXPECT_FALSE(command.output().consumed())
        << "Congrats! b/5955618 seems to be fixed";
  }

  {  // Cancel of Conversion in password field
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToConversionWithAiueo(&session, converter.get());
    SwitchInputFieldType(commands::Context::PASSWORD, &session);

    // Actually this works well because Cancel command in conversion mode
    // is mapped into ConvertCancel not EditCancel.
    commands::Command command;
    EXPECT_TRUE(TestSendKey("ESC", &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_TRUE(SendKey("ESC", &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_FALSE(command.output().has_result());

    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  }

  {  // Cancel of Reverse conversion in password field
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);
    SwitchInputFieldType(commands::Context::PASSWORD, &session);

    commands::Command command;

    // "[MO]" is a converted string like Kanji.
    // "MO" is an input string like Hiragana.
    SetupCommandForReverseConversion("[MO]", command.mutable_input());
    SetupMockForReverseConversion("[MO]", "MO", converter.get());
    EXPECT_TRUE(session.SendCommand(&command));

    // Actually this works well because Cancel command in conversion mode
    // is mapped into ConvertCancel not EditCancel.
    EXPECT_TRUE(TestSendKey("ESC", &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_TRUE(SendKey("ESC", &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_FALSE(command.output().has_result());
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);

    // The second escape key will be mapped into EditCancel.
    EXPECT_TRUE(TestSendKey("ESC", &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_TRUE(SendKey("ESC", &session, &command));
    // This behavior is the bug of b/5955618.
    EXPECT_FALSE(command.output().consumed())
        << "Congrats! b/5955618 seems to be fixed";
    EXPECT_RESULT("[MO]", command);
  }
}

// TODO(matsuzakit): Update the expected result when b/5955618 is fixed.
TEST_F(SessionTest, CancelAndIMEOffInPasswordModeIssue5955618) {
  config::Config config;
  {
    constexpr absl::string_view kCustomKeymapTable =
        "status\tkey\tcommand\n"
        "Precomposition\thankaku/zenkaku\tCancelAndIMEOff\n"
        "Composition\thankaku/zenkaku\tCancelAndIMEOff\n"
        "Conversion\thankaku/zenkaku\tCancelAndIMEOff\n";
    config.set_session_keymap(config::Config::CUSTOM);
    config.set_custom_keymap_table(kCustomKeymapTable);
  }
  Segments segments_mo;
  {
    Segment* segment;
    segment = segments_mo.add_segment();
    segment->set_key("MO");
    segment->add_candidate()->value = "MOCHA";
    segment->add_candidate()->value = "MOZUKU";
  }

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  {  // Cancel of Precomposition and deactivate IME in password field.
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);
    SwitchInputFieldType(commands::Context::PASSWORD, &session);

    commands::Command command;
    EXPECT_TRUE(TestSendKey("hankaku/zenkaku", &session, &command));
    EXPECT_TRUE(command.output().consumed());

    EXPECT_TRUE(SendKey("hankaku/zenkaku", &session, &command));
    // This behavior is the bug of b/5955618.
    // The result of TestSendKey and SendKey should be the same in terms of
    // |consumed()|.
    EXPECT_FALSE(command.output().consumed())
        << "Congrats! b/5955618 seems to be fixed";
    EXPECT_EQ(GetComposition(command), "");
    EXPECT_EQ(command.output().candidate_window().candidate_size(), 0);
    EXPECT_FALSE(command.output().has_result());
    // Current behavior seems to be a bug.
    // This command should deactivate the IME.
    ASSERT_FALSE(command.output().has_status())
        << "Congrats! b/5955618 seems to be fixed.";
    // Ideally the following condition should be satisfied.
    // EXPECT_FALSE(command.output().status().activated());
  }

  {  // Cancel of Composition and deactivate IME in password field
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);
    SwitchInputFieldType(commands::Context::PASSWORD, &session);

    commands::Command command;
    EXPECT_TRUE(TestSendKey("hankaku/zenkaku", &session, &command));
    EXPECT_TRUE(command.output().consumed());

    EXPECT_TRUE(SendKey("hankaku/zenkaku", &session, &command));
    // This behavior is the bug of b/5955618.
    // The result of TestSendKey and SendKey should be the same in terms of
    // |consumed()|.
    EXPECT_FALSE(command.output().consumed())
        << "Congrats! b/5955618 seems to be fixed";
    EXPECT_EQ(GetComposition(command), "");
    EXPECT_EQ(command.output().candidate_window().candidate_size(), 0);
    EXPECT_FALSE(command.output().has_result());
    // Following behavior seems to be a bug.
    // This command should deactivate the IME.
    ASSERT_FALSE(command.output().has_status())
        << "Congrats! b/5955618 seems to be fixed.";
    // Ideally the following condition should be satisfied.
    // EXPECT_FALSE(command.output().status().activated());
  }

  {  // Cancel of Conversion and deactivate IME in password field
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToConversionWithAiueo(&session, converter.get());
    SwitchInputFieldType(commands::Context::PASSWORD, &session);

    commands::Command command;
    EXPECT_TRUE(TestSendKey("hankaku/zenkaku", &session, &command));
    EXPECT_TRUE(command.output().consumed());
    command.Clear();
    // This behavior is the bug of b/5955618.
    // The result of TestSendKey and SendKey should be the same in terms of
    // |consumed()|.
    EXPECT_FALSE(command.output().consumed())
        << "Congrats! b/5955618 seems to be fixed";
    EXPECT_EQ(GetComposition(command), "");
    EXPECT_EQ(command.output().candidate_window().candidate_size(), 0);
    EXPECT_FALSE(command.output().has_result());
    // Following behavior seems to be a bug.
    // This command should deactivate the IME.
    ASSERT_FALSE(command.output().has_status())
        << "Congrats! b/5955618 seems to be fixed.";
    // Ideally the following condition should be satisfied.
    // EXPECT_FALSE(command.output().status().activated());
  }

  {  // Cancel of Reverse conversion and deactivate IME in password field
    Session session(engine);
    auto key_map_manager = std::make_shared<keymap::KeyMapManager>(config);
    session.SetConfig(config);
    session.SetKeyMapManager(key_map_manager);
    InitSessionToPrecomposition(&session);
    SwitchInputFieldType(commands::Context::PASSWORD, &session);

    commands::Command command;

    // "[MO]" is a converted string like Kanji.
    // "MO" is an input string like Hiragana.
    SetupCommandForReverseConversion("[MO]", command.mutable_input());
    SetupMockForReverseConversion("[MO]", "MO", converter.get());
    EXPECT_TRUE(session.SendCommand(&command));

    EXPECT_TRUE(TestSendKey("hankaku/zenkaku", &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_TRUE(SendKey("hankaku/zenkaku", &session, &command));
    // This behavior is the bug of b/5955618.
    // The result of TestSendKey and SendKey should be the same in terms of
    // |consumed()|.
    EXPECT_FALSE(command.output().consumed())
        << "Congrats! b/5955618 seems to be fixed";
    EXPECT_RESULT("[MO]", command);
    ASSERT_TRUE(command.output().has_status());
    // This behavior is the bug of b/5955618. IME should be deactivated.
    EXPECT_TRUE(command.output().status().activated())
        << "Congrats! b/5955618 seems to be fixed";
  }
}

TEST_F(SessionTest, DoNothingOnCompositionKeepingSuggestWindow) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  Segments segments_mo;
  {
    Segment* segment;
    segment = segments_mo.add_segment();
    segment->set_key("MO");
    segment->add_candidate()->value = "MOCHA";
    segment->add_candidate()->value = "MOZUKU";
  }
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments_mo), Return(true)));

  commands::Command command;
  SendKey("M", &session, &command);
  EXPECT_TRUE(command.output().has_candidate_window());

  SendKey("Ctrl", &session, &command);
  EXPECT_TRUE(command.output().has_candidate_window());
}

TEST_F(SessionTest, ModeChangeOfConvertAtPunctuations) {
  config::Config config;
  config.set_use_auto_conversion(true);

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  session.SetConfig(config);
  InitSessionToPrecomposition(&session);

  Segments segments_a_conv;
  {
    Segment* segment;
    segment = segments_a_conv.add_segment();
    segment->set_key("あ");
    segment->add_candidate()->value = "あ";
  }
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments_a_conv), Return(true)));

  commands::Command command;
  SendKey("a", &session, &command);  // "あ|" (composition)
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);

  SendKey(".", &session, &command);  // "あ。|" (conversion)
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

  SendKey("ESC", &session, &command);  // "あ。|" (composition)
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);

  SendKey("Left", &session, &command);  // "あ|。" (composition)
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);

  SendKey("i", &session, &command);  // "あい|。" (should be composition)
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
}

TEST_F(SessionTest, SuppressSuggestion) {
  Session session(*mock_data_engine_);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  SendKey("a", &session, &command);
  EXPECT_TRUE(command.output().has_candidate_window());

  command.Clear();
  session.EditCancel(&command);
  EXPECT_FALSE(command.output().has_candidate_window());

  // Default behavior.
  SendKey("d", &session, &command);
  EXPECT_TRUE(command.output().has_candidate_window());

  // Suppress suggestion context
  SetSendKeyCommand("e", &command);
  command.mutable_input()->mutable_context()->set_suppress_suggestion(true);
  session.SendKey(&command);
  EXPECT_FALSE(command.output().has_candidate_window());

  // With an invalid identifier.  It should be the same with the
  // default behavior.
  SetSendKeyCommand("i", &command);
  command.mutable_input()->mutable_context()->add_experimental_features(
      "invalid_identifier");
  session.SendKey(&command);
  EXPECT_TRUE(command.output().has_candidate_window());

}

TEST_F(SessionTest, CandidateActionFooterUsesCompactConfiguredKeyNames) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Conversion\tCtrl Delete\tDeleteSelectedCandidate\n",
      &session);

  commands::Output output;
  commands::CandidateWindow* window = output.mutable_candidate_window();
  window->set_category(commands::CONVERSION);
  window->set_focused_index(0);
  window->mutable_footer()->set_label("Ctrl+Delで候補非表示");
  commands::CandidateWindow_Candidate* candidate = window->add_candidate();
  candidate->set_index(0);
  candidate->mutable_annotation()->set_suppressible(true);

  SessionTestPeer(session).MaybeUpdateCandidateActionFooter(&output);

  ASSERT_TRUE(window->has_footer());
  EXPECT_EQ(window->footer().label(), "Ctrl+Delで候補非表示");
  EXPECT_FALSE(window->footer().logo_visible());
}

TEST_F(SessionTest, CandidateActionFooterUsesConfiguredConversionShortcut) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Conversion\tAlt Delete\tDeleteSelectedCandidate\n",
      &session);

  commands::Output output;
  commands::CandidateWindow* window = output.mutable_candidate_window();
  window->set_category(commands::CONVERSION);
  window->set_focused_index(0);
  window->mutable_footer()->set_label("Ctrl+Delで候補非表示");
  commands::CandidateWindow_Candidate* candidate = window->add_candidate();
  candidate->set_index(0);
  candidate->mutable_annotation()->set_suppressible(true);

  SessionTestPeer(session).MaybeUpdateCandidateActionFooter(&output);

  ASSERT_TRUE(window->has_footer());
  EXPECT_EQ(window->footer().label(), "Alt+Delで候補非表示");
  EXPECT_FALSE(window->footer().logo_visible());
}

TEST_F(SessionTest, CandidateActionFooterUsesPredictionSpecificShortcut) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Prediction\tCtrl Backspace\tDeleteSelectedCandidate\n"
      "Conversion\tAlt Delete\tDeleteSelectedCandidate\n",
      &session);

  commands::Output output;
  commands::CandidateWindow* window = output.mutable_candidate_window();
  window->set_category(commands::PREDICTION);
  window->set_focused_index(0);
  window->mutable_footer()->set_label("Ctrl+Delで履歴削除");
  commands::CandidateWindow_Candidate* candidate = window->add_candidate();
  candidate->set_index(0);
  candidate->mutable_annotation()->set_deletable(true);

  SessionTestPeer(session).MaybeUpdateCandidateActionFooter(&output);

  ASSERT_TRUE(window->has_footer());
  EXPECT_EQ(window->footer().label(), "Ctrl+Bkspで履歴削除");
  EXPECT_FALSE(window->footer().logo_visible());
}

TEST_F(SessionTest, CandidateActionFooterClearsLabelWithoutActionBinding) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Conversion\tCtrl Delete\tCancel\n",
      &session);

  commands::Output output;
  commands::CandidateWindow* window = output.mutable_candidate_window();
  window->set_category(commands::CONVERSION);
  window->set_focused_index(0);
  window->mutable_footer()->set_label("Ctrl+Delで候補非表示");
  commands::CandidateWindow_Candidate* candidate = window->add_candidate();
  candidate->set_index(0);
  candidate->mutable_annotation()->set_suppressible(true);

  SessionTestPeer(session).MaybeUpdateCandidateActionFooter(&output);

  ASSERT_TRUE(window->has_footer());
  EXPECT_FALSE(window->footer().has_label());
  EXPECT_FALSE(window->footer().logo_visible());
}

TEST_F(SessionTest, DeleteHistory) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("delete");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->key = "delete";
  candidate->content_key = candidate->key;
  candidate->value = "DeleteHistory";
  candidate->content_value = candidate->value;
  candidate->attributes |= converter::Attribute::USER_HISTORY_PREDICTION;
  EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .WillRepeatedly(DoAll(SetArgPointee<2>(segments), Return(true)));

  // Type "del". Preedit = "でl".
  commands::Command command;
  EXPECT_TRUE(SendKey("d", &session, &command));
  EXPECT_TRUE(SendKey("e", &session, &command));
  EXPECT_TRUE(SendKey("l", &session, &command));
  EXPECT_PREEDIT("でl", command);

  // Start prediction. Preedit = "DeleteHistory".
  command.Clear();
  EXPECT_TRUE(session.PredictAndConvert(&command));
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 1);
  const auto& annotation =
      command.output().candidate_window().candidate(0).annotation();
  EXPECT_TRUE(annotation.deletable());
  EXPECT_FALSE(annotation.suppressible());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_PREEDIT("DeleteHistory", command);

  // Ctrl+Delete must perform the advertised history deletion, not suppression.
  EXPECT_CALL(*converter, DeleteCandidateFromHistory(_, 0, 0))
      .WillOnce(Return(true));
  EXPECT_CALL(*converter, AddSuppressionEntry(_, _)).Times(0);
  EXPECT_TRUE(SendKey("Ctrl Delete", &session, &command));
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  EXPECT_PREEDIT("でl", command);
}

TEST_F(SessionTest, SuppressLastPredictionCandidate) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("delete");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->key = "delete";
  candidate->content_key = candidate->key;
  candidate->value = "HideCandidate";
  candidate->content_value = candidate->value;
  EXPECT_CALL(*converter, StartPredictionWithPreviousSuggestion(_, _, _))
      .WillOnce(DoAll(SetArgPointee<2>(segments), Return(true)));

  commands::Command command;
  EXPECT_TRUE(SendKey("d", &session, &command));
  EXPECT_TRUE(SendKey("e", &session, &command));
  EXPECT_TRUE(SendKey("l", &session, &command));
  EXPECT_PREEDIT("でl", command);

  command.Clear();
  ASSERT_TRUE(session.PredictAndConvert(&command));
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_EQ(command.output().candidate_window().candidate_size(), 1);
  const auto& window = command.output().candidate_window();
  EXPECT_EQ(window.category(), commands::PREDICTION);
  EXPECT_FALSE(window.candidate(0).annotation().deletable());
  EXPECT_TRUE(window.candidate(0).annotation().suppressible());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_PREEDIT("HideCandidate", command);

  // The last prediction candidate may be suppressed. Mock the refreshed
  // suggestion returning no candidates, and verify the session keeps preedit.
  EXPECT_CALL(*converter, DeleteCandidateFromHistory(_, _, _)).Times(0);
  EXPECT_CALL(*converter, AddSuppressionEntry("delete", "HideCandidate"))
      .WillOnce(Return(true));
  EXPECT_CALL(*converter, StartPrediction(_, _)).WillOnce(Return(false));
  ASSERT_TRUE(SendKey("Ctrl Delete", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  EXPECT_PREEDIT("でl", command);
  EXPECT_FALSE(command.output().has_candidate_window());
  EXPECT_FALSE(command.output().has_result());
}

TEST_F(SessionTest, SendKeyWithKeyStringDirect) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToDirect(&session);

  commands::Command command;
  constexpr absl::string_view kZa = "ざ";
  SetSendKeyCommandWithKeyString(kZa, &command);
  EXPECT_TRUE(session.TestSendKey(&command));
  EXPECT_FALSE(command.output().consumed());
  command.mutable_output()->Clear();
  EXPECT_TRUE(session.SendKey(&command));
  EXPECT_FALSE(command.output().consumed());
}

TEST_F(SessionTest, SendKeyWithKeyString) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;

  // Test for precomposition state.
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  constexpr absl::string_view kZa = "ざ";
  SetSendKeyCommandWithKeyString(kZa, &command);
  EXPECT_TRUE(session.TestSendKey(&command));
  EXPECT_TRUE(command.output().consumed());
  command.mutable_output()->Clear();
  EXPECT_TRUE(session.SendKey(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_PREEDIT(kZa, command);

  command.Clear();

  // Test for composition state.
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  constexpr absl::string_view kOnsenManju = "♨饅頭";
  SetSendKeyCommandWithKeyString(kOnsenManju, &command);
  EXPECT_TRUE(session.TestSendKey(&command));
  EXPECT_TRUE(command.output().consumed());
  command.mutable_output()->Clear();
  EXPECT_TRUE(session.SendKey(&command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_PREEDIT(absl::StrCat(kZa, kOnsenManju), command);
}

TEST_F(SessionTest, IndirectImeOnOff) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  {
    commands::Command command;
    // IMEOff
    SendSpecialKey(commands::KeyEvent::OFF, &session, &command);
  }
  {
    commands::Command command;
    // 'a'
    TestSendKeyWithModeAndActivated("a", true, commands::HIRAGANA, &session,
                                    &command);
    EXPECT_TRUE(command.output().consumed());
  }
  {
    commands::Command command;
    // 'a'
    SendKeyWithModeAndActivated("a", true, commands::HIRAGANA, &session,
                                &command);
    EXPECT_TRUE(command.output().consumed());
    EXPECT_TRUE(command.output().has_status());
    EXPECT_TRUE(command.output().status().activated())
        << "Should be activated.";
  }
  {
    commands::Command command;
    // 'a'
    TestSendKeyWithModeAndActivated("a", false, commands::HIRAGANA, &session,
                                    &command);
    EXPECT_FALSE(command.output().consumed());
  }
  {
    commands::Command command;
    // 'a'
    SendKeyWithModeAndActivated("a", false, commands::HIRAGANA, &session,
                                &command);
    EXPECT_FALSE(command.output().consumed());
    EXPECT_FALSE(command.output().has_result())
        << "Indirect IME off flushes ongoing composition";
    EXPECT_TRUE(command.output().has_status());
    EXPECT_FALSE(command.output().status().activated())
        << "Should be inactivated.";
  }
}

TEST_F(SessionTest, MakeSureIMEOn) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToDirect(&session);

  {
    commands::Command command;
    SetSendCommandCommand(commands::SessionCommand::TURN_ON_IME, &command);

    ASSERT_TRUE(session.SendCommand(&command));
    EXPECT_TRUE(command.output().consumed());
    ASSERT_TRUE(command.output().has_status());
    EXPECT_TRUE(command.output().status().activated());
  }

  {
    // Make sure we can change the input mode.
    commands::Command command;
    SetSendCommandCommand(commands::SessionCommand::TURN_ON_IME, &command);
    command.mutable_input()->mutable_command()->set_composition_mode(
        commands::FULL_KATAKANA);

    ASSERT_TRUE(session.SendCommand(&command));
    EXPECT_TRUE(command.output().consumed());
    ASSERT_TRUE(command.output().has_status());
    EXPECT_TRUE(command.output().status().activated());
    EXPECT_EQ(command.output().status().mode(), commands::FULL_KATAKANA);
  }

  {
    // Make sure we can change the input mode again.
    commands::Command command;
    SetSendCommandCommand(commands::SessionCommand::TURN_ON_IME, &command);
    command.mutable_input()->mutable_command()->set_composition_mode(
        commands::HIRAGANA);

    ASSERT_TRUE(session.SendCommand(&command));
    EXPECT_TRUE(command.output().consumed());
    ASSERT_TRUE(command.output().has_status());
    EXPECT_TRUE(command.output().status().activated());
    EXPECT_EQ(command.output().status().mode(), commands::HIRAGANA);
  }

  {
    // commands::DIRECT is not supported for the composition_mode.
    commands::Command command;
    SetSendCommandCommand(commands::SessionCommand::TURN_ON_IME, &command);
    command.mutable_input()->mutable_command()->set_composition_mode(
        commands::DIRECT);
    EXPECT_FALSE(session.SendCommand(&command));
  }
}

TEST_F(SessionTest, MakeSureIMEOff) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  {
    commands::Command command;
    SetSendCommandCommand(commands::SessionCommand::TURN_OFF_IME, &command);

    ASSERT_TRUE(session.SendCommand(&command));
    EXPECT_TRUE(command.output().consumed());
    ASSERT_TRUE(command.output().has_status());
    EXPECT_FALSE(command.output().status().activated());
  }

  {
    // Make sure we can change the input mode.
    commands::Command command;
    SetSendCommandCommand(commands::SessionCommand::TURN_OFF_IME, &command);
    command.mutable_input()->mutable_command()->set_composition_mode(
        commands::FULL_KATAKANA);

    ASSERT_TRUE(session.SendCommand(&command));
    EXPECT_TRUE(command.output().consumed());
    ASSERT_TRUE(command.output().has_status());
    EXPECT_FALSE(command.output().status().activated());
    EXPECT_EQ(command.output().status().mode(), commands::FULL_KATAKANA);
  }

  {
    // Make sure we can change the input mode again.
    commands::Command command;
    SetSendCommandCommand(commands::SessionCommand::TURN_OFF_IME, &command);
    command.mutable_input()->mutable_command()->set_composition_mode(
        commands::HIRAGANA);

    ASSERT_TRUE(session.SendCommand(&command));
    EXPECT_TRUE(command.output().consumed());
    ASSERT_TRUE(command.output().has_status());
    EXPECT_FALSE(command.output().status().activated());
    EXPECT_EQ(command.output().status().mode(), commands::HIRAGANA);
  }

  {
    // commands::DIRECT is not supported for the composition_mode.
    commands::Command command;
    SetSendCommandCommand(commands::SessionCommand::TURN_OFF_IME, &command);
    command.mutable_input()->mutable_command()->set_composition_mode(
        commands::DIRECT);
    EXPECT_FALSE(session.SendCommand(&command));
  }
}

TEST_F(SessionTest, MakeSureIMEOffWithCommitComposition) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  // Make sure SessionCommand::TURN_OFF_IME terminates the existing
  // composition.

  InitSessionToPrecomposition(&session);

  // Set up converter.
  {
    commands::Command command;
    InsertCharacterChars("aiueo", &session, &command);
  }

  // Send SessionCommand::TURN_OFF_IME to commit composition.
  {
    commands::Command command;
    SetSendCommandCommand(commands::SessionCommand::TURN_OFF_IME, &command);
    command.mutable_input()->mutable_command()->set_composition_mode(
        commands::FULL_KATAKANA);
    ASSERT_TRUE(session.SendCommand(&command));
    EXPECT_RESULT("あいうえお", command);
    EXPECT_TRUE(command.output().consumed());
    ASSERT_TRUE(command.output().has_status());
    EXPECT_FALSE(command.output().status().activated());
    EXPECT_EQ(command.output().status().mode(), commands::FULL_KATAKANA);
  }
}

TEST_F(SessionTest, DeleteCandidateFromHistory) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  // InitSessionToConversionWithAiueo initializes candidates as follows:
  // 0:あいうえお, 1:アイウエオ, -3:aiueo, -4:AIUEO, ...
  {
    // A test case to delete focused candidate (i.e. without candidate ID).
    Session session(engine);
    InitSessionToConversionWithAiueo(&session, converter.get());

    EXPECT_CALL(*converter, DeleteCandidateFromHistory(_, 0, 0))
        .WillOnce(Return(true));

    commands::Command command;
    session.DeleteCandidateFromHistory(&command);

    Mock::VerifyAndClearExpectations(converter.get());
  }
  {
    // A test case to delete candidate by ID.
    Session session(engine);
    InitSessionToConversionWithAiueo(&session, converter.get());

    EXPECT_CALL(*converter, DeleteCandidateFromHistory(_, 0, 1))
        .WillOnce(Return(true));

    commands::Command command;
    SetSendCommandCommand(
        commands::SessionCommand::DELETE_CANDIDATE_FROM_HISTORY, &command);
    command.mutable_input()->mutable_command()->set_id(1);
    session.DeleteCandidateFromHistory(&command);

    Mock::VerifyAndClearExpectations(converter.get());
  }
}

TEST_F(SessionTest, SetConfig) {
  auto config =
      std::make_shared<config::Config>(config::ConfigHandler::DefaultConfig());
  config->set_session_keymap(config::Config::CUSTOM);
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  session_peer.PushUndoContext();
  session.SetConfig(config);

  EXPECT_EQ(config.get(), &session_peer.context_()->GetConfig());
  // SetConfig() resets undo context.
  EXPECT_TRUE(session_peer.undo_contexts_().empty());
}

TEST_F(SessionTest, ClearCompositionByBackspace) {
  // The internal candidate list should be cleared when the composition is
  // cleared by backspace.
  Segments segments;
  {
    // Set up a mock conversion result.
    Segment* segment;
    segment = segments.add_segment();
    segment->set_key("あ");
    segment->add_candidate()->value = "あ";
  }

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  Session session(engine);
  InitSessionToPrecomposition(&session, *mobile_request_);
  commands::Command command;

  EXPECT_TRUE(SendKey("1", &session, &command));
  EXPECT_SINGLE_SEGMENT("あ", command);
  EXPECT_TRUE(command.output().has_all_candidate_words());

  EXPECT_TRUE(SendKey("Backspace", &session, &command));
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_all_candidate_words());

  // Input mode switch command can output the current internal candidate list,
  // which should be cleared by the above backspace.
  session.CompositionModeSwitchKanaType(&command);
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_all_candidate_words());
}

TEST_F(SessionTest, ClearCompositionByEscape) {
  // The internal candidate list should be cleared when the composition is
  // cleared by escape.
  Segments segments;
  {
    // Set up a mock conversion result.
    Segment* segment;
    segment = segments.add_segment();
    segment->set_key("あ");
    segment->add_candidate()->value = "あ";
  }

  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  EXPECT_CALL(*converter, StartPrediction(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));

  Session session(engine);
  InitSessionToPrecomposition(&session, *mobile_request_);
  commands::Command command;

  EXPECT_TRUE(SendKey("1", &session, &command));
  EXPECT_SINGLE_SEGMENT("あ", command);
  EXPECT_TRUE(command.output().has_all_candidate_words());

  EXPECT_TRUE(SendKey("Escape", &session, &command));
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_all_candidate_words());

  // Input mode switch command can output the current internal candidate list,
  // which should be cleared by the above backspace.
  session.CompositionModeSwitchKanaType(&command);
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(command.output().has_all_candidate_words());
}

TEST_F(SessionTest, RequestNWP) {
  MockEngine engine;
  auto converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  {
    // Set up a mock suggestion result.
    Segments segments;
    Segment* segment;
    segment = segments.add_segment();
    segment->set_key("");
    AddCandidate("predicted", "predicted", segment);
    EXPECT_CALL(*converter, StartPrediction(_, _))
        .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  }

  commands::Command command;
  command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
  command.mutable_input()->mutable_command()->set_type(
      commands::SessionCommand::REQUEST_NWP);
  command.mutable_input()->set_request_suggestion(true);

  EXPECT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().has_all_candidate_words());
  EXPECT_EQ(command.output().all_candidate_words().candidates_size(), 1);
  EXPECT_EQ(command.output().all_candidate_words().candidates(0).value(),
            "predicted");
  Mock::VerifyAndClearExpectations(converter.get());

  // If request_suggestion is false, StartPrediction should not be called.
  command.Clear();
  command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
  command.mutable_input()->mutable_command()->set_type(
      commands::SessionCommand::REQUEST_NWP);
  command.mutable_input()->set_request_suggestion(false);
  EXPECT_FALSE(session.SendCommand(&command));
  EXPECT_CALL(*converter, StartPrediction(_, _)).Times(0);
  EXPECT_FALSE(command.output().has_all_candidate_words());
}

TEST_F(SessionTest,
       CommitAfterMultiSegmentConvertCancelLearnsSegmentedHiragana) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterString("おつかれぺん", "abcdef", &session, &command);

  Segments conversion_segments;
  Segment* segment = conversion_segments.add_segment();
  segment->set_key("おつかれ");
  AddCandidate("おつかれ", "お疲れ", segment);
  AddCandidate("おつかれ", "おつかれ", segment);
  segment = conversion_segments.add_segment();
  segment->set_key("ぺん");
  AddCandidate("ぺん", "ペン", segment);
  AddCandidate("ぺん", "ぺん", segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(conversion_segments), Return(true)));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);

  command.Clear();
  ASSERT_TRUE(session.ConvertCancel(&command));
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);

  Segments committed_segments;
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(Invoke([&committed_segments](
                           const ConversionRequest&,
                           Segments* segments) {
        committed_segments = *segments;
      }));

  command.Clear();
  ASSERT_TRUE(session.Commit(&command));

  ASSERT_EQ(committed_segments.conversion_segments_size(), 2);
  const Segment& first = committed_segments.conversion_segment(0);
  ASSERT_EQ(first.candidates_size(), 1);
  EXPECT_EQ(first.segment_type(), Segment::FIXED_VALUE);
  EXPECT_EQ(first.key(), "おつかれ");
  EXPECT_EQ(first.candidate(0).key, "おつかれ");
  EXPECT_EQ(first.candidate(0).content_key, "おつかれ");
  EXPECT_EQ(first.candidate(0).value, "おつかれ");
  EXPECT_EQ(first.candidate(0).content_value, "おつかれ");
  EXPECT_NE(first.candidate(0).attributes & converter::Attribute::RERANKED,
            0);

  const Segment& second = committed_segments.conversion_segment(1);
  ASSERT_EQ(second.candidates_size(), 1);
  EXPECT_EQ(second.segment_type(), Segment::FIXED_VALUE);
  EXPECT_EQ(second.key(), "ぺん");
  EXPECT_EQ(second.candidate(0).key, "ぺん");
  EXPECT_EQ(second.candidate(0).content_key, "ぺん");
  EXPECT_EQ(second.candidate(0).value, "ぺん");
  EXPECT_EQ(second.candidate(0).content_value, "ぺん");
  EXPECT_NE(second.candidate(0).attributes & converter::Attribute::RERANKED,
            0);
}

TEST_F(SessionTest,
       DirectCommitPunctuationAfterMultiSegmentConvertCancelLearnsSegmentedHiragana) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);

  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_auto_conversion(false);
  config.set_use_direct_commit(true);
  config.set_direct_commit_key(config::Config::DIRECT_COMMIT_KUTEN);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterString("おつかれぺん", "abcdef", &session, &command);

  Segments conversion_segments;
  Segment* segment = conversion_segments.add_segment();
  segment->set_key("おつかれ");
  AddCandidate("おつかれ", "お疲れ", segment);
  AddCandidate("おつかれ", "おつかれ", segment);
  segment = conversion_segments.add_segment();
  segment->set_key("ぺん");
  AddCandidate("ぺん", "ペン", segment);
  AddCandidate("ぺん", "ぺん", segment);

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(conversion_segments), Return(true)));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);

  command.Clear();
  ASSERT_TRUE(session.ConvertCancel(&command));
  ASSERT_EQ(session.context().state(), ImeContext::COMPOSITION);

  Segments committed_segments;
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillOnce(Invoke([&committed_segments](
                           const ConversionRequest&,
                           Segments* segments) {
        committed_segments = *segments;
      }));

  command.Clear();
  ASSERT_TRUE(SendKey(".", &session, &command));

  EXPECT_TRUE(command.output().consumed());
  EXPECT_RESULT_AND_KEY("おつかれぺん。", "おつかれぺん。", command);
  EXPECT_TRUE(session_peer.pending_direct_commit_learning_().pending);
  EXPECT_EQ(session_peer.pending_direct_commit_learning_().key,
            "おつかれぺん");
  EXPECT_EQ(session_peer.pending_direct_commit_learning_().value,
            "おつかれぺん");

  ASSERT_EQ(committed_segments.conversion_segments_size(), 2);
  const Segment& first = committed_segments.conversion_segment(0);
  ASSERT_EQ(first.candidates_size(), 1);
  EXPECT_EQ(first.key(), "おつかれ");
  EXPECT_EQ(first.candidate(0).key, "おつかれ");
  EXPECT_EQ(first.candidate(0).content_key, "おつかれ");
  EXPECT_EQ(first.candidate(0).value, "おつかれ");
  EXPECT_EQ(first.candidate(0).content_value, "おつかれ");
  EXPECT_NE(first.candidate(0).attributes & converter::Attribute::RERANKED,
            0);

  const Segment& second = committed_segments.conversion_segment(1);
  ASSERT_EQ(second.candidates_size(), 1);
  EXPECT_EQ(second.key(), "ぺん");
  EXPECT_EQ(second.candidate(0).key, "ぺん");
  EXPECT_EQ(second.candidate(0).content_key, "ぺん");
  EXPECT_EQ(second.candidate(0).value, "ぺん");
  EXPECT_EQ(second.candidate(0).content_value, "ぺん");
  EXPECT_NE(second.candidate(0).attributes & converter::Attribute::RERANKED,
            0);
}

namespace {
Segments CreateMultiSegmentTestData() {
  Segments segments;

  Segment* seg0 = segments.add_segment();
  seg0->set_key("わたしの");
  converter::Candidate* cand0_0 = seg0->add_candidate();
  cand0_0->value = "私の";
  cand0_0->key = "わたしの";
  cand0_0->content_key = "わたしの";
  cand0_0->converted_segment_count = 1;
  converter::Candidate* cand0_1 = seg0->add_candidate();
  cand0_1->value = "私の名前は";
  cand0_1->key = "わたしのなまえは";
  cand0_1->content_key = "わたしのなまえは";
  cand0_1->converted_segment_count = 2;

  Segment* seg1 = segments.add_segment();
  seg1->set_key("なまえは");
  converter::Candidate* cand1_0 = seg1->add_candidate();
  cand1_0->value = "名前は";
  cand1_0->key = "なまえは";
  cand1_0->content_key = "なまえは";
  cand1_0->converted_segment_count = 1;

  Segment* seg2 = segments.add_segment();
  seg2->set_key("なかのです");
  converter::Candidate* cand2_0 = seg2->add_candidate();
  cand2_0->value = "中野です";
  cand2_0->key = "なかのです";
  cand2_0->content_key = "なかのです";
  cand2_0->converted_segment_count = 1;

  return segments;
}
}  // namespace

TEST_F(SessionTest, MultiSegmentSelectionFocusRightAndLeft) {
  MockEngine engine;
  auto converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("watasinonamaehanakanodesu", &session, &command);

  Segments segments = CreateMultiSegmentTestData();
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_CALL(*converter, FocusSegmentValue(_, _, _))
      .WillRepeatedly(Return(true));
  EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
      .WillRepeatedly([](Segments* segs, size_t seg_idx, int cand_idx) {
        if (seg_idx < segs->conversion_segments_size()) {
          segs->mutable_conversion_segment(seg_idx)->move_candidate(cand_idx,
                                                                    0);
        }
        return true;
      });
  EXPECT_CALL(*converter, FinishConversion(_, _)).Times(::testing::AtLeast(1));

  command.Clear();
  session.Convert(&command);
  ASSERT_TRUE(command.output().has_preedit());

  // Select "私の名前は" (candidate 1 on segment 0).
  command.Clear();
  session.ConvertNext(&command);
  ASSERT_TRUE(command.output().has_preedit());
  ASSERT_GT(command.output().preedit().segment_size(), 0);
  ASSERT_EQ(command.output().preedit().segment(0).value(), "私の名前は");

  // Preedit: [私の名前は] 中野です
  const size_t segment_count = command.output().preedit().segment_size();
  EXPECT_GE(segment_count, 2);

  // Focus right -> moves to next segment ("中野です").
  command.Clear();
  session.SegmentFocusRight(&command);
  EXPECT_EQ(command.output().preedit().segment_size(), segment_count);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "私の名前は");

  // Focus left -> moves back to "私の名前は".
  command.Clear();
  session.SegmentFocusLeft(&command);
  // Preedit should remain: [私の名前は] 中野です ("中野です" must NOT
  // disappear)
  EXPECT_EQ(command.output().preedit().segment_size(), segment_count);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "私の名前は");
  for (size_t i = 1; i < segment_count; ++i) {
    EXPECT_FALSE(command.output().preedit().segment(i).value().empty());
  }

  // Change candidate on segment 0 back to a single-segment candidate.
  // "名前は" must NOT disappear from preedit.
  command.Clear();
  session.ConvertNext(&command);
  ASSERT_TRUE(command.output().has_preedit());
  EXPECT_GT(command.output().preedit().segment_size(), segment_count);
  EXPECT_NE(command.output().preedit().segment(0).value(), "私の名前は");

  std::string full_preedit;
  for (int i = 0; i < command.output().preedit().segment_size(); ++i) {
    full_preedit += command.output().preedit().segment(i).value();
  }
  EXPECT_TRUE(absl::StrContains(full_preedit, "名前は") ||
              absl::StrContains(full_preedit, "なまえは"));
  EXPECT_TRUE(absl::StrContains(full_preedit, "中野") ||
              absl::StrContains(full_preedit, "中ノ") ||
              absl::StrContains(full_preedit, "なか"));

  // Cycle back to "私の名前は" and commit.
  command.Clear();
  session.ConvertNext(&command);
  ASSERT_TRUE(command.output().has_preedit());
  ASSERT_EQ(command.output().preedit().segment(0).value(), "私の名前は");

  // Commit the conversion.
  command.Clear();
  session.Commit(&command);
  ASSERT_TRUE(command.output().has_result());
  EXPECT_TRUE(
      absl::StartsWith(command.output().result().value(), "私の名前は"));
}

TEST_F(SessionTest, MultiSegmentSelectionCommitDirect) {
  MockEngine engine;
  auto converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("watasinonamaehanakanodesu", &session, &command);

  Segments segments = CreateMultiSegmentTestData();
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_CALL(*converter, FocusSegmentValue(_, _, _))
      .WillRepeatedly(Return(true));
  EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
      .WillRepeatedly([](Segments* segs, size_t seg_idx, int cand_idx) {
        if (seg_idx < segs->conversion_segments_size()) {
          segs->mutable_conversion_segment(seg_idx)->move_candidate(cand_idx,
                                                                    0);
        }
        return true;
      });
  EXPECT_CALL(*converter, FinishConversion(_, _)).Times(::testing::AtLeast(1));

  command.Clear();
  session.Convert(&command);
  ASSERT_TRUE(command.output().has_preedit());

  // Select "私の名前は"
  command.Clear();
  session.ConvertNext(&command);
  ASSERT_TRUE(command.output().has_preedit());
  ASSERT_EQ(command.output().preedit().segment(0).value(), "私の名前は");

  // Commit directly without moving focus.
  command.Clear();
  session.Commit(&command);
  ASSERT_TRUE(command.output().has_result());
  EXPECT_TRUE(
      absl::StartsWith(command.output().result().value(), "私の名前は"));
}

TEST_F(SessionTest, MultiSegmentSelectionCancel) {
  MockEngine engine;
  auto converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("watasinonamaehanakanodesu", &session, &command);

  Segments segments = CreateMultiSegmentTestData();
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_CALL(*converter, FocusSegmentValue(_, _, _))
      .WillRepeatedly(Return(true));
  EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
      .WillRepeatedly([](Segments* segs, size_t seg_idx, int cand_idx) {
        if (seg_idx < segs->conversion_segments_size()) {
          segs->mutable_conversion_segment(seg_idx)->move_candidate(cand_idx,
                                                                    0);
        }
        return true;
      });
  EXPECT_CALL(*converter, CancelConversion(_)).Times(::testing::AtLeast(1));

  command.Clear();
  session.Convert(&command);
  ASSERT_TRUE(command.output().has_preedit());

  // Select "私の名前は"
  command.Clear();
  session.ConvertNext(&command);
  ASSERT_TRUE(command.output().has_preedit());
  ASSERT_EQ(command.output().preedit().segment(0).value(), "私の名前は");

  // Focus right
  command.Clear();
  session.SegmentFocusRight(&command);

  // Cancel conversion -> returns to composition/preedit.
  command.Clear();
  session.ConvertCancel(&command);
  ASSERT_TRUE(command.output().has_preedit());
  EXPECT_EQ(command.output().preedit().segment_size(), 1);
  EXPECT_EQ(command.output().preedit().segment(0).value(),
            "わたしのなまえはなかのです");
}

TEST_F(SessionTest, MultiSegmentSubmitCandidate) {
  MockEngine engine;
  auto converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);

  commands::Command command;
  InsertCharacterChars("kokodehakimonowonugu", &session, &command);

  Segments segments;
  {
    Segment* seg0 = segments.add_segment();
    seg0->set_key("ここでは");
    converter::Candidate* cand0_0 = seg0->add_candidate();
    cand0_0->value = "ここでは";
    cand0_0->key = "ここでは";
    cand0_0->content_key = "ここでは";
    cand0_0->converted_segment_count = 1;
    converter::Candidate* cand0_1 = seg0->add_candidate();
    cand0_1->value = "ここで履物を";
    cand0_1->key = "ここではきものを";
    cand0_1->content_key = "ここではきものを";
    cand0_1->converted_segment_count = 2;

    Segment* seg1 = segments.add_segment();
    seg1->set_key("きものを");
    converter::Candidate* cand1_0 = seg1->add_candidate();
    cand1_0->value = "着物を";
    cand1_0->key = "きものを";
    cand1_0->content_key = "きものを";
    cand1_0->converted_segment_count = 1;

    Segment* seg2 = segments.add_segment();
    seg2->set_key("ぬぐ");
    converter::Candidate* cand2_0 = seg2->add_candidate();
    cand2_0->value = "脱ぐ";
    cand2_0->key = "ぬぐ";
    cand2_0->content_key = "ぬぐ";
    cand2_0->converted_segment_count = 1;
  }

  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<1>(segments), Return(true)));
  EXPECT_CALL(*converter, FocusSegmentValue(_, _, _))
      .WillRepeatedly(Return(true));
  EXPECT_CALL(*converter, CommitSegments(_, _))
      .WillOnce([](Segments* segs, const auto& candidate_ids) {
        EXPECT_EQ(candidate_ids.size(), 1);
        EXPECT_EQ(candidate_ids[0], 1);
        Segment* seg0 = segs->mutable_conversion_segment(0);
        seg0->move_candidate(1, 0);
        seg0->set_segment_type(Segment::SUBMITTED);
        seg0->set_key("ここではきものを");
        seg0->mutable_candidate(0)->converted_segment_count = 1;
        segs->erase_segments(segs->history_segments_size(), 1);
        return true;
      });
  EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
      .WillRepeatedly([](Segments* segs, size_t seg_idx, int cand_idx) {
        if (seg_idx < segs->conversion_segments_size()) {
          segs->mutable_conversion_segment(seg_idx)->move_candidate(cand_idx,
                                                                    0);
        }
        return true;
      });
  EXPECT_CALL(*converter, FinishConversion(_, _)).Times(::testing::AtLeast(1));

  command.Clear();
  session.Convert(&command);
  ASSERT_TRUE(command.output().has_preedit());

  // Submit multi-segment candidate "ここで履物を" (id 1) via mobile tap.
  command.Clear();
  SetSendCommandCommand(commands::SessionCommand::SUBMIT_CANDIDATE, &command);
  command.mutable_input()->mutable_command()->set_id(1);
  session.SendCommand(&command);

  // "ここで履物を" is committed, and only "脱ぐ" remains in preedit (NOT
  // "着物を脱ぐ").
  ASSERT_TRUE(command.output().has_result());
  EXPECT_EQ(command.output().result().value(), "ここで履物を");
  ASSERT_TRUE(command.output().has_preedit());
  EXPECT_EQ(command.output().preedit().segment_size(), 1);
  EXPECT_EQ(command.output().preedit().segment(0).value(), "脱ぐ");

  // Commit the remaining segment.
  command.Clear();
  session.Commit(&command);
  ASSERT_TRUE(command.output().has_result());
  EXPECT_EQ(command.output().result().value(), "脱ぐ");
}

namespace {
bool SendZenzSessionCallback(Session* session,
                             const commands::SessionCommand& callback,
                             commands::Command* command) {
  command->Clear();
  command->mutable_input()->set_type(commands::Input::SEND_COMMAND);
  *command->mutable_input()->mutable_command() = callback;
  return session->SendCommand(command);
}

}  // namespace

namespace {
// |segment_count| segments of five characters each, shown as they are read.
void SetLongLiveConversion(SessionTestPeer* peer, int segment_count) {
  std::string key;
  commands::Preedit preedit;
  for (int i = 0; i < segment_count; ++i) {
    commands::Preedit::Segment* segment = preedit.add_segment();
    segment->set_key("あいうえお");
    segment->set_value("あいうえお");
    segment->set_value_length(5);
    key += "あいうえお";
  }
  peer->context_()->set_state(ImeContext::CONVERSION);
  peer->live_conversion_active_() = true;
  peer->live_conversion_key_() = key;
  peer->live_conversion_value_() = key;
  peer->live_conversion_preedit_output_() = preedit;
}
}  // namespace

namespace {

// Mozc's conversion of the reading: one segment.
Segments OneSegment(absl::string_view key, absl::string_view value) {
  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key(key);
  converter::Candidate* candidate = segment->add_candidate();
  candidate->key = candidate->content_key = std::string(key);
  candidate->value = candidate->content_value = std::string(value);
  return segments;
}

zenz::ZenzTokenInfo VerifyToken(
    std::string bytes, float logprob,
    std::vector<std::pair<std::string, float>> top) {
  zenz::ZenzTokenInfo token;
  token.bytes = std::move(bytes);
  token.logprob = logprob;
  for (auto& [b, lp] : top) {
    token.top.push_back({std::move(b), lp});
  }
  return token;
}

// Answers checks: Zenz prefers 愛 to あ at the start of あいうえお, and agrees
// with every character of anything else.
// A scorer that answers too late for any wait.
class BlockingZenzClient final : public ZenzClient {
 public:
  bool IsAvailable() const override { return true; }
  ZenzLiveResponse Convert(const ZenzLiveRequest& request) override {
    std::this_thread::sleep_for(std::chrono::milliseconds(600));
    ZenzLiveResponse response;
    response.generation = request.generation;
    response.key = request.key;
    return response;
  }
};

class ZenzVerifyAnswerClient final : public ZenzClient {
 public:
  // The prompts the client is asked about.
  struct Prompts {
    std::mutex mutex;
    std::vector<std::string> prompts;
  };

  explicit ZenzVerifyAnswerClient(std::shared_ptr<std::atomic<int>> calls,
                                  std::shared_ptr<Prompts> prompts = nullptr,
                                  absl::Duration delay = absl::ZeroDuration(),
                                  std::shared_ptr<std::atomic<bool>> agrees =
                                      nullptr)
      : calls_(std::move(calls)),
        prompts_(std::move(prompts)),
        delay_(delay),
        agrees_(std::move(agrees)) {}

  bool IsAvailable() const override { return true; }

  ZenzLiveResponse Convert(const ZenzLiveRequest& request) override {
    absl::SleepFor(delay_);
    ZenzLiveResponse response;
    response.generation = request.generation;
    response.key = request.key;
    response.ok = request.verify;
    const std::string& target = request.verify_target;
    for (size_t i = 0; i < target.size();) {
      const size_t n = strings::OneCharLen(target[i]);
      const std::string ch = target.substr(i, n);
      if (i == 0 && ch == "あ" && (agrees_ == nullptr || !agrees_->load())) {
        response.tokens.push_back(
            VerifyToken(ch, -4.0f, {{"愛", -0.1f}, {"あ", -4.0f}}));
      } else {
        response.tokens.push_back(VerifyToken(ch, -0.1f, {{ch, -0.1f}}));
      }
      i += n;
    }
    response.tokens.push_back(VerifyToken("", -0.01f, {{"", -0.01f}}));
    if (prompts_ != nullptr) {
      std::lock_guard<std::mutex> lock(prompts_->mutex);
      prompts_->prompts.push_back(request.prompt);
    }
    calls_->fetch_add(1);
    return response;
  }

 private:
  std::shared_ptr<std::atomic<int>> calls_;
  std::shared_ptr<Prompts> prompts_;
  absl::Duration delay_;
  // While it holds, the text checked is answered as it is (no fix).
  std::shared_ptr<std::atomic<bool>> agrees_;
};

}  // namespace

TEST_F(SessionTest, ZenzVerifyFixesLiveConversionAlongMozcPaths) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);
  SetLongLiveConversion(&session_peer, 1);

  commands::Command command;
  ASSERT_TRUE(session_peer.MaybeScheduleZenzLiveCorrection(&command));
  ASSERT_TRUE(session_peer.pending_zenz_live_().pending);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(
          SetArgPointee<1>(OneSegment("あいうえお", "あいうえお")),
          Return(true)));

  // Mozc's path starting with 愛.
  EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
      .WillOnce([](const ConversionRequest& request,
                   const SurfacePrefixConstraint& constraint,
                   Segments* segments, SurfacePrefixOutcome* outcome) {
        EXPECT_EQ(constraint.prefix, "愛");
        EXPECT_TRUE(request.options().without_side_effects);
        segments->clear_conversion_segments();
        Segment* segment = segments->add_segment();
        segment->set_key("あいうえお");
        converter::Candidate* candidate = segment->add_candidate();
        candidate->key = candidate->content_key = "あいうえお";
        candidate->value = candidate->content_value = "愛うえお";
        *outcome = SurfacePrefixOutcome::kApplied;
        return true;
      });

  auto calls = std::make_shared<std::atomic<int>>(0);
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls));
  ASSERT_TRUE(command.output().has_callback());
  commands::SessionCommand next = command.output().callback().session_command();
  ASSERT_TRUE(SendZenzSessionCallback(&session, next, &command));
  // Check, fix, check again: each ask waits a little for the answer, and
  // takes the next check's too when it comes in time.
  for (int i = 0; i < 100 && command.output().has_callback(); ++i) {
    std::this_thread::sleep_for(std::chrono::milliseconds(2));
    next = command.output().callback().session_command();
    ASSERT_TRUE(SendZenzSessionCallback(&session, next, &command));
  }
  EXPECT_EQ(calls->load(), 2);
  EXPECT_EQ(session_peer.zenz_live_value_(), "愛うえお")
      << command.output().zenz_live_correction_debug();
}

TEST_F(SessionTest, ZenzVerifyKeepsMozcWhenZenzAgrees) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);
  SetLongLiveConversion(&session_peer, 1);
  // Mozc already shows 愛うえお: nothing to fix.
  session_peer.live_conversion_value_() = "愛うえお";
  session_peer.live_conversion_preedit_output_().mutable_segment(0)->set_value(
      "愛うえお");
  session_peer.live_conversion_preedit_output_()
      .mutable_segment(0)
      ->set_value_length(4);

  commands::Command command;
  ASSERT_TRUE(session_peer.MaybeScheduleZenzLiveCorrection(&command));
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(
          SetArgPointee<1>(OneSegment("あいうえお", "愛うえお")), Return(true)));
  EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
      .Times(0);
  auto calls = std::make_shared<std::atomic<int>>(0);
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls));
  commands::SessionCommand next = command.output().callback().session_command();
  ASSERT_TRUE(SendZenzSessionCallback(&session, next, &command));
  // The ask waits a little for the answer; ask again while it says to.
  for (int i = 0; i < 100 && command.output().has_callback(); ++i) {
    std::this_thread::sleep_for(std::chrono::milliseconds(2));
    next = command.output().callback().session_command();
    ASSERT_TRUE(SendZenzSessionCallback(&session, next, &command));
  }
  EXPECT_EQ(calls->load(), 1);
  EXPECT_EQ(command.output().zenz_live_correction_debug(),
            "zenz_verify_mozc_stands");
}

// Mozc's あい|う絵お, 絵 the user's word, and Zenz's fix along 愛: the fix is
// taken only if it keeps 絵 as the user's word in its place; the same
// character elsewhere is not the user's word.
TEST_F(SessionTest, ZenzVerifyKeepsTheUsersWordInItsPlace) {
  auto fix_with_users_word = [&](bool fix_keeps_the_word) -> std::string {
    MockEngine engine;
    std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
    Session session(engine);
    SessionTestPeer session_peer(session);
    InitSessionToPrecomposition(&session);

    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(true);
    config.set_use_zenz_live_correction(true);
    session.SetConfig(config);
    SetLongLiveConversion(&session_peer, 1);
    session_peer.live_conversion_value_() = "あいう絵お";
    session_peer.live_conversion_preedit_output_().mutable_segment(0)->set_value(
        "あいう絵お");

    auto add = [](Segments* segments, absl::string_view key,
                  absl::string_view value, absl::string_view content_key,
                  absl::string_view content_value, bool user) {
      Segment* segment = segments->add_segment();
      segment->set_key(key);
      converter::Candidate* candidate = segment->add_candidate();
      candidate->key = std::string(key);
      candidate->value = std::string(value);
      candidate->content_key = std::string(content_key);
      candidate->content_value = std::string(content_value);
      if (user) {
        candidate->attributes = converter::Attribute::USER_DICTIONARY;
      }
    };
    Segments mozc;
    add(&mozc, "あい", "あい", "あい", "あい", false);
    add(&mozc, "うえお", "う絵お", "え", "絵", true);

    commands::Command command;
    if (!session_peer.MaybeScheduleZenzLiveCorrection(&command)) {
      return "not scheduled";
    }
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
    EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
        .WillRepeatedly([&](const ConversionRequest&,
                            const SurfacePrefixConstraint& constraint,
                            Segments* segments, SurfacePrefixOutcome* outcome) {
          EXPECT_EQ(constraint.prefix, "愛");
          segments->clear_conversion_segments();
          if (fix_keeps_the_word) {
            add(segments, "あい", "愛い", "あい", "愛い", false);
            add(segments, "うえお", "う絵お", "え", "絵", true);
          } else {
            // 絵 is no longer the user's word; a 絵 of the system's elsewhere.
            add(segments, "あいうえお", "愛い絵うお", "あいうえお", "愛い絵うお",
                false);
          }
          *outcome = SurfacePrefixOutcome::kApplied;
          return true;
        });
    auto calls = std::make_shared<std::atomic<int>>(0);
    session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
        std::make_unique<ZenzVerifyAnswerClient>(calls));
    commands::SessionCommand next = command.output().callback().session_command();
    EXPECT_TRUE(SendZenzSessionCallback(&session, next, &command));
    for (int i = 0; i < 100 && command.output().has_callback(); ++i) {
      std::this_thread::sleep_for(std::chrono::milliseconds(2));
      next = command.output().callback().session_command();
      EXPECT_TRUE(SendZenzSessionCallback(&session, next, &command));
    }
    if (!session_peer.zenz_live_value_().empty()) {
      return session_peer.zenz_live_value_();
    }
    return command.output().zenz_live_correction_debug();
  };
  EXPECT_EQ(fix_with_users_word(true), "愛いう絵お");
  EXPECT_EQ(fix_with_users_word(false), "zenz_verify_user_word_changed");
}

TEST_F(SessionTest, ZenzVerifyOnSpaceShowsTheFixedConversion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  Segments mozc;
  SetAiueo(&mozc);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
  EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
      .WillRepeatedly([](const ConversionRequest&,
                         const SurfacePrefixConstraint& constraint,
                         Segments* segments, SurfacePrefixOutcome* outcome) {
        EXPECT_EQ(constraint.prefix, "愛");
        segments->clear_conversion_segments();
        Segment* segment = segments->add_segment();
        segment->set_key("あいうえお");
        converter::Candidate* candidate = segment->add_candidate();
        candidate->key = candidate->content_key = "あいうえお";
        candidate->value = candidate->content_value = "愛うえお";
        *outcome = SurfacePrefixOutcome::kApplied;
        return true;
      });
  auto calls = std::make_shared<std::atomic<int>>(0);
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  // The composition stays while Zenz checks.
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  EXPECT_TRUE(command.output().zenz_live_correction_pending());
  for (int i = 0; i < 200 && session.context().state() != ImeContext::CONVERSION;
       ++i) {
    std::this_thread::sleep_for(std::chrono::milliseconds(2));
    ASSERT_TRUE(command.output().has_callback());
    const commands::SessionCommand next =
        command.output().callback().session_command();
    ASSERT_TRUE(SendZenzSessionCallback(&session, next, &command));
  }
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_PREEDIT("愛うえお", command);
  EXPECT_EQ(calls->load(), 2);
  EXPECT_EQ(command.output().zenz_live_correction_debug(),
            "zenz_verify_space_fixed");
}

TEST_F(SessionTest, ZenzVerifyOnSpaceFixCanBeTurnedDown) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  Segments mozc;
  SetAiueo(&mozc);
  mozc.mutable_conversion_segment(0)->mutable_candidate(0)->content_value =
      "あいうえお";
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
  EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
      .WillRepeatedly([](const ConversionRequest&,
                         const SurfacePrefixConstraint& constraint,
                         Segments* segments, SurfacePrefixOutcome* outcome) {
        segments->clear_conversion_segments();
        Segment* segment = segments->add_segment();
        segment->set_key("あいうえお");
        converter::Candidate* candidate = segment->add_candidate();
        candidate->key = candidate->content_key = "あいうえお";
        candidate->value = candidate->content_value = "愛うえお";
        *outcome = SurfacePrefixOutcome::kApplied;
        return true;
      });
  auto calls = std::make_shared<std::atomic<int>>(0);
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  for (int i = 0; i < 200 && session.context().state() != ImeContext::CONVERSION;
       ++i) {
    std::this_thread::sleep_for(std::chrono::milliseconds(2));
    ASSERT_TRUE(command.output().has_callback());
    const commands::SessionCommand next =
        command.output().callback().session_command();
    ASSERT_TRUE(SendZenzSessionCallback(&session, next, &command));
  }
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_PREEDIT("愛うえお", command);
  // The fix alone turns nothing down.
  EXPECT_FALSE(session_peer.zenz_rejection_reverted_().has_value());
  // Ctrl+Delete brings back Mozc's text, and its commit will turn the fix
  // down.
  command.Clear();
  ASSERT_TRUE(SendKey("Ctrl Delete", &session, &command));
  EXPECT_TRUE(command.output().consumed());
  EXPECT_PREEDIT("あいうえお", command);
  EXPECT_FALSE(command.output().has_candidate_window());
  ASSERT_TRUE(session_peer.zenz_rejection_reverted_().has_value());
  EXPECT_EQ(session_peer.zenz_rejection_reverted_()->value, "あいうえお");
  EXPECT_FALSE(session_peer.zenz_rejection_reverted_()->changes.empty());
  // Mozc's text is no fix: Ctrl+Delete again is Mozc's, on the candidate.
  EXPECT_FALSE(session_peer.zenz_space_fix_().has_value());
}

// Once the candidates are opened on Space's fix, Ctrl+Delete is Mozc's, on
// the candidate the list selects: it brings nothing back and turns nothing
// down.
TEST_F(SessionTest, ZenzSpaceFixCtrlDeleteInTheListIsMozcs) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  Segments mozc;
  SetAiueo(&mozc);
  mozc.mutable_conversion_segment(0)->mutable_candidate(0)->content_value =
      "あいうえお";
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
  EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
      .WillRepeatedly([](const ConversionRequest&,
                         const SurfacePrefixConstraint& constraint,
                         Segments* segments, SurfacePrefixOutcome* outcome) {
        segments->clear_conversion_segments();
        Segment* segment = segments->add_segment();
        segment->set_key("あいうえお");
        for (const char* value : {"愛うえお", "あいうえお"}) {
          converter::Candidate* candidate = segment->add_candidate();
          candidate->key = candidate->content_key = "あいうえお";
          candidate->value = candidate->content_value = value;
        }
        *outcome = SurfacePrefixOutcome::kApplied;
        return true;
      });
  auto calls = std::make_shared<std::atomic<int>>(0);
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  for (int i = 0; i < 200 && session.context().state() != ImeContext::CONVERSION;
       ++i) {
    std::this_thread::sleep_for(std::chrono::milliseconds(2));
    ASSERT_TRUE(command.output().has_callback());
    const commands::SessionCommand next =
        command.output().callback().session_command();
    ASSERT_TRUE(SendZenzSessionCallback(&session, next, &command));
  }
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  ASSERT_TRUE(session_peer.zenz_space_fix_().has_value());
  // The list opens on the next candidate, Mozc's word.
  command.Clear();
  ASSERT_TRUE(SendKey("Space", &session, &command));
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_PREEDIT("あいうえお", command);
  command.Clear();
  ASSERT_TRUE(SendKey("Ctrl Delete", &session, &command));
  EXPECT_FALSE(session_peer.zenz_rejection_reverted_().has_value());
  // Picking Mozc's word from the list turns nothing down either.
  command.Clear();
  ASSERT_TRUE(SendKey("Enter", &session, &command));
  EXPECT_FALSE(session_peer.zenz_rejection_reverted_().has_value());
}

TEST_F(SessionTest, ZenzTurnDownIsForgottenBackInTheReading) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  Segments mozc;
  SetAiueo(&mozc);
  mozc.mutable_conversion_segment(0)->mutable_candidate(0)->content_value =
      "あいうえお";
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
  EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
      .WillRepeatedly([](const ConversionRequest&,
                         const SurfacePrefixConstraint& constraint,
                         Segments* segments, SurfacePrefixOutcome* outcome) {
        segments->clear_conversion_segments();
        Segment* segment = segments->add_segment();
        segment->set_key("あいうえお");
        converter::Candidate* candidate = segment->add_candidate();
        candidate->key = candidate->content_key = "あいうえお";
        candidate->value = candidate->content_value = "愛うえお";
        *outcome = SurfacePrefixOutcome::kApplied;
        return true;
      });
  auto calls = std::make_shared<std::atomic<int>>(0);
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  for (int i = 0; i < 200 && session.context().state() != ImeContext::CONVERSION;
       ++i) {
    std::this_thread::sleep_for(std::chrono::milliseconds(2));
    ASSERT_TRUE(command.output().has_callback());
    const commands::SessionCommand next =
        command.output().callback().session_command();
    ASSERT_TRUE(SendZenzSessionCallback(&session, next, &command));
  }
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_PREEDIT("愛うえお", command);
  command.Clear();
  ASSERT_TRUE(SendKey("Ctrl Delete", &session, &command));
  ASSERT_TRUE(session_peer.zenz_rejection_reverted_().has_value());
  // Escape goes back to the reading: no text is shown that could turn the
  // fix down, and committing the same text later is not a turn-down.
  command.Clear();
  ASSERT_TRUE(session.ConvertCancel(&command));
  EXPECT_FALSE(session_peer.zenz_rejection_reverted_().has_value());
}

namespace {

// かたが|はし: Mozc's 方が|橋, Zenz's fix 肩が|箸 shown first.
Segments KatagaHasi() {
  Segments segments;
  Segment* segment = segments.add_segment();
  segment->set_key("かたが");
  for (const auto& [value, content] :
       {std::pair<std::string, std::string>{"肩が", "肩"}, {"方が", "方"}}) {
    converter::Candidate* candidate = segment->add_candidate();
    candidate->key = "かたが";
    candidate->content_key = "かた";
    candidate->value = value;
    candidate->content_value = content;
  }
  segment = segments.add_segment();
  segment->set_key("はし");
  for (const char* value : {"箸", "橋"}) {
    converter::Candidate* candidate = segment->add_candidate();
    candidate->key = candidate->content_key = "はし";
    candidate->value = candidate->content_value = value;
  }
  return segments;
}

std::vector<engine::ZenzPlacedChange> KatagaHasiChanges() {
  return engine::ZenzPlacedChangesBetween(
      {{"かたが", "方が", "かた", "方"}, {"はし", "橋", "はし", "橋"}},
      {{"かたが", "肩が", "かた", "肩"}, {"はし", "箸", "はし", "箸"}});
}

constexpr char kSegmentKeymap[] =
    "status\tkey\tcommand\n"
    "Composition\tSpace\tConvert\n"
    "Conversion\tSpace\tConvertNext\n"
    "Conversion\tRight\tSegmentFocusRight\n"
    "Conversion\tLeft\tSegmentFocusLeft\n"
    "Conversion\tEnter\tCommit\n"
    "Conversion\tShift Down\tCommitOnlyFirstSegment\n"
    "Conversion\tEscape\tCancel\n"
    "Composition\tEnter\tCommit\n";

// The converter's commits, as the real one makes them.
void ExpectCommitsOfSegments(MockConverter* converter) {
  const auto commit = [](Segments* segments, size_t index, int candidate,
                         Segment::SegmentType type) {
    index += segments->history_segments_size();
    if (index >= segments->segments_size()) {
      return false;
    }
    Segment* segment = segments->mutable_segment(index);
    if (candidate < 0 || candidate >= segment->candidates_size()) {
      return false;
    }
    segment->set_segment_type(type);
    segment->move_candidate(candidate, 0);
    return true;
  };
  EXPECT_CALL(*converter, FocusSegmentValue(_, _, _))
      .WillRepeatedly(Return(true));
  EXPECT_CALL(*converter, CommitSegmentValue(_, _, _))
      .WillRepeatedly([commit](Segments* segments, size_t index,
                               int candidate) {
        return commit(segments, index, candidate, Segment::FIXED_VALUE);
      });
  EXPECT_CALL(*converter, CommitSegments(_, _))
      .WillRepeatedly([commit](Segments* segments,
                               absl::Span<const size_t> candidates) {
        for (const size_t candidate : candidates) {
          if (!commit(segments, 0, static_cast<int>(candidate),
                      Segment::SUBMITTED)) {
            return false;
          }
        }
        return true;
      });
}

const engine::ZenzChange kKataChange{"かた", "方", "肩"};
const engine::ZenzChange kHasiChange{"はし", "橋", "箸"};

}  // namespace

// Space showed Zenz's fix 肩が箸 of Mozc's 方が橋; the changes the user put
// back to Mozc's words, segment by segment, are turned down.
TEST_F(SessionTest, ZenzFixTurnedDownBySegment) {
  struct Case {
    const char* name;
    // Mozc's candidate is picked in these segments.
    bool put_back_kata;
    bool put_back_hasi;
    bool commit_first_segment_only;
    std::vector<engine::ZenzChange> expected;
  };
  const Case kCases[] = {
      {"put back one", false, true, false, {kHasiChange}},
      {"put back both", true, true, false, {kKataChange, kHasiChange}},
      {"keep both", false, false, false, {}},
      {"first segment only", true, true, true, {kKataChange}},
  };
  engine::ZenzRejectionStore& store = engine::ZenzRejectionStore::Instance();
  for (const Case& c : kCases) {
    SCOPED_TRACE(c.name);
    store.Clear();
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);
    Session session(engine);
    SetCustomKeymapForSession(kSegmentKeymap, &session);
    SessionTestPeer session_peer(session);
    InitSessionToPrecomposition(&session);
    config::Config config = session.context().GetConfig();
    config.set_use_live_conversion(false);
    session.SetConfig(config);
    commands::Capability capability;
    capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
    session.set_client_capability(capability);

    commands::Command command;
    InsertCharacterChars("katagahasi", &session, &command);
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillRepeatedly(DoAll(SetArgPointee<1>(KatagaHasi()), Return(true)));
    ExpectCommitsOfSegments(converter.get());
    command.Clear();
    ASSERT_TRUE(session.Convert(&command));
    ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
    EXPECT_PREEDIT("肩が箸", command);
    session_peer.zenz_rejection_reverted_().emplace();
    session_peer.zenz_rejection_reverted_()->value = "方が橋";
    session_peer.zenz_rejection_reverted_()->changes = KatagaHasiChanges();

    if (c.put_back_kata) {
      command.Clear();
      ASSERT_TRUE(SendKey("Space", &session, &command));
    }
    command.Clear();
    ASSERT_TRUE(SendKey("Right", &session, &command));
    if (c.put_back_hasi) {
      command.Clear();
      // Space goes to the next candidate.
      ASSERT_TRUE(SendKey("Space", &session, &command));
    }
    command.Clear();
    if (c.commit_first_segment_only) {
      ASSERT_TRUE(SendKey("Left", &session, &command));
      command.Clear();
      ASSERT_TRUE(SendKey("Shift Down", &session, &command));
      EXPECT_RESULT("方が", command);
      // The change in the rest waits for the commit of the rest.
      ASSERT_TRUE(session_peer.zenz_rejection_reverted_().has_value());
      EXPECT_EQ(
          engine::ZenzChangesOf(session_peer.zenz_rejection_reverted_()->changes),
          std::vector<engine::ZenzChange>{kHasiChange});
    } else {
      ASSERT_TRUE(SendKey("Enter", &session, &command));
      EXPECT_FALSE(session_peer.zenz_rejection_reverted_().has_value());
    }
    for (const engine::ZenzChange& change : {kKataChange, kHasiChange}) {
      EXPECT_EQ(store.Contains(change),
                std::find(c.expected.begin(), c.expected.end(), change) !=
                    c.expected.end())
          << change.reading;
    }
    // Undo takes back exactly what the commit turned down.
    command.Clear();
    SetSendCommandCommand(commands::SessionCommand::UNDO, &command);
    ASSERT_TRUE(session.SendCommand(&command));
    EXPECT_TRUE(command.output().has_deletion_range());
    EXPECT_FALSE(store.Contains(kKataChange));
    EXPECT_FALSE(store.Contains(kHasiChange));
    // Undo of a partial commit brings back the whole conversion and what
    // waits for its commit; after a full commit nothing waits.
    EXPECT_EQ(session_peer.zenz_rejection_reverted_().has_value(),
              c.commit_first_segment_only);
  }
  store.Clear();
}

// Undo of a partial commit brings Zenz's fix in the whole conversion back:
// putting Mozc's word back and committing then turns that change down.
TEST_F(SessionTest, ZenzFixTurnedDownAfterUndoOfAPartialCommit) {
  engine::ZenzRejectionStore& store = engine::ZenzRejectionStore::Instance();
  store.Clear();
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(kSegmentKeymap, &session);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);
  config::Config config = session.context().GetConfig();
  config.set_use_live_conversion(false);
  session.SetConfig(config);
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);

  commands::Command command;
  InsertCharacterChars("katagahasi", &session, &command);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(KatagaHasi()), Return(true)));
  ExpectCommitsOfSegments(converter.get());
  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  EXPECT_PREEDIT("肩が箸", command);
  session_peer.zenz_rejection_reverted_().emplace();
  session_peer.zenz_rejection_reverted_()->value = "方が橋";
  session_peer.zenz_rejection_reverted_()->changes = KatagaHasiChanges();

  command.Clear();
  ASSERT_TRUE(SendKey("Shift Down", &session, &command));
  EXPECT_RESULT("肩が", command);
  command.Clear();
  SetSendCommandCommand(commands::SessionCommand::UNDO, &command);
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().has_deletion_range());
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_PREEDIT("肩が箸", command);
  ASSERT_TRUE(session_peer.zenz_rejection_reverted_().has_value());
  EXPECT_EQ(session_peer.zenz_rejection_reverted_()->value, "方が橋");

  // 橋 is put back; 肩 stays.
  command.Clear();
  ASSERT_TRUE(SendKey("Right", &session, &command));
  command.Clear();
  // Space goes to the next candidate.
  ASSERT_TRUE(SendKey("Space", &session, &command));
  command.Clear();
  ASSERT_TRUE(SendKey("Enter", &session, &command));
  EXPECT_RESULT("肩が橋", command);
  EXPECT_FALSE(store.Contains(kKataChange));
  EXPECT_TRUE(store.Contains(kHasiChange));

  // Undo of that full commit takes the turn-down back and leaves nothing
  // waiting, as before.
  command.Clear();
  SetSendCommandCommand(commands::SessionCommand::UNDO, &command);
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_FALSE(store.Contains(kHasiChange));
  EXPECT_FALSE(session_peer.zenz_rejection_reverted_().has_value());
  store.Clear();
}

// Undo goes back commit by commit: after a partial commit and the commit of
// the rest, the second Undo brings the whole conversion back with Zenz's fix
// waiting for its commit.
TEST_F(SessionTest, ZenzFixTurnedDownAfterTwoUndos) {
  engine::ZenzRejectionStore& store = engine::ZenzRejectionStore::Instance();
  store.Clear();
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(kSegmentKeymap, &session);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);
  config::Config config = session.context().GetConfig();
  config.set_use_live_conversion(false);
  session.SetConfig(config);
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);

  commands::Command command;
  InsertCharacterChars("katagahasi", &session, &command);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(KatagaHasi()), Return(true)));
  ExpectCommitsOfSegments(converter.get());
  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  EXPECT_PREEDIT("肩が箸", command);
  session_peer.zenz_rejection_reverted_().emplace();
  session_peer.zenz_rejection_reverted_()->value = "方が橋";
  session_peer.zenz_rejection_reverted_()->changes = KatagaHasiChanges();

  command.Clear();
  ASSERT_TRUE(SendKey("Shift Down", &session, &command));
  EXPECT_RESULT("肩が", command);
  command.Clear();
  ASSERT_TRUE(SendKey("Enter", &session, &command));
  EXPECT_RESULT("箸", command);
  EXPECT_FALSE(session_peer.zenz_rejection_reverted_().has_value());

  // Undo of the commit of the rest: nothing waits, as after a full commit.
  command.Clear();
  SetSendCommandCommand(commands::SessionCommand::UNDO, &command);
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().has_deletion_range());
  EXPECT_FALSE(session_peer.zenz_rejection_reverted_().has_value());
  // Undo of the partial commit: the whole conversion and its fix.
  command.Clear();
  SetSendCommandCommand(commands::SessionCommand::UNDO, &command);
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().has_deletion_range());
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_PREEDIT("肩が箸", command);
  ASSERT_TRUE(session_peer.zenz_rejection_reverted_().has_value());
  EXPECT_EQ(session_peer.zenz_rejection_reverted_()->value, "方が橋");

  // 橋 is put back; 肩 stays.
  command.Clear();
  ASSERT_TRUE(SendKey("Right", &session, &command));
  command.Clear();
  // Space goes to the next candidate.
  ASSERT_TRUE(SendKey("Space", &session, &command));
  command.Clear();
  ASSERT_TRUE(SendKey("Enter", &session, &command));
  EXPECT_RESULT("肩が橋", command);
  EXPECT_FALSE(store.Contains(kKataChange));
  EXPECT_TRUE(store.Contains(kHasiChange));
  store.Clear();
}

// Each Undo takes back the turn-downs of its own commit: after a partial
// commit and the commit of the rest, which turned down a change each.
TEST_F(SessionTest, ZenzTurnDownsTakenBackUndoByUndo) {
  engine::ZenzRejectionStore& store = engine::ZenzRejectionStore::Instance();
  store.Clear();
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(kSegmentKeymap, &session);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);
  config::Config config = session.context().GetConfig();
  config.set_use_live_conversion(false);
  session.SetConfig(config);
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);

  commands::Command command;
  InsertCharacterChars("katagahasi", &session, &command);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(KatagaHasi()), Return(true)));
  ExpectCommitsOfSegments(converter.get());
  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  EXPECT_PREEDIT("肩が箸", command);
  session_peer.zenz_rejection_reverted_().emplace();
  session_peer.zenz_rejection_reverted_()->value = "方が橋";
  session_peer.zenz_rejection_reverted_()->changes = KatagaHasiChanges();

  // 方 is put back and committed alone, then 橋 in the rest.
  command.Clear();
  ASSERT_TRUE(SendKey("Space", &session, &command));
  command.Clear();
  ASSERT_TRUE(SendKey("Shift Down", &session, &command));
  EXPECT_RESULT("方が", command);
  EXPECT_TRUE(store.Contains(kKataChange));
  command.Clear();
  // Space goes to the next candidate.
  ASSERT_TRUE(SendKey("Space", &session, &command));
  command.Clear();
  ASSERT_TRUE(SendKey("Enter", &session, &command));
  EXPECT_RESULT("橋", command);
  EXPECT_TRUE(store.Contains(kHasiChange));

  command.Clear();
  SetSendCommandCommand(commands::SessionCommand::UNDO, &command);
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().has_deletion_range());
  EXPECT_TRUE(store.Contains(kKataChange));
  EXPECT_FALSE(store.Contains(kHasiChange));
  command.Clear();
  SetSendCommandCommand(commands::SessionCommand::UNDO, &command);
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().has_deletion_range());
  EXPECT_FALSE(store.Contains(kKataChange));
  EXPECT_FALSE(store.Contains(kHasiChange));
  store.Clear();
}

// Zenz's fix in the second segment came while the first segment's commit
// waited for the check: the rest shows it, so putting Mozc's word back there
// and committing turns it down.
TEST_F(SessionTest, ZenzFixNotSeenBeforeAPartialCommitWaitsInTheRest) {
  engine::ZenzRejectionStore& store = engine::ZenzRejectionStore::Instance();
  store.Clear();
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(kSegmentKeymap, &session);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);
  config::Config config = session.context().GetConfig();
  config.set_use_live_conversion(false);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterChars("katagahasi", &session, &command);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(KatagaHasi()), Return(true)));
  ExpectCommitsOfSegments(converter.get());
  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  EXPECT_PREEDIT("肩が箸", command);
  // Mozc wrote 肩が橋; Zenz's fix 箸 is in the second segment.
  session_peer.zenz_rejection_reverted_().emplace();
  session_peer.zenz_rejection_reverted_()->value = "肩が橋";
  session_peer.zenz_rejection_reverted_()->changes =
      engine::ZenzPlacedChangesBetween(
          {{"かたが", "肩が", "かた", "肩"}, {"はし", "橋", "はし", "橋"}},
          {{"かたが", "肩が", "かた", "肩"}, {"はし", "箸", "はし", "箸"}});
  ASSERT_EQ(session_peer.zenz_rejection_reverted_()->changes.size(), 1);
  // The fix is not on screen yet: the check goes on.
  session_peer.pending_zenz_live_().pending = true;

  command.Clear();
  ASSERT_TRUE(SendKey("Shift Down", &session, &command));
  EXPECT_RESULT("肩が", command);
  EXPECT_PREEDIT("箸", command);
  ASSERT_TRUE(session_peer.zenz_rejection_reverted_().has_value());
  EXPECT_EQ(
      engine::ZenzChangesOf(session_peer.zenz_rejection_reverted_()->changes),
      std::vector<engine::ZenzChange>{kHasiChange});
  session_peer.pending_zenz_live_().pending = false;

  command.Clear();
  // Space goes to the next candidate.
  ASSERT_TRUE(SendKey("Space", &session, &command));
  command.Clear();
  ASSERT_TRUE(SendKey("Enter", &session, &command));
  EXPECT_RESULT("橋", command);
  EXPECT_TRUE(store.Contains(kHasiChange));
  store.Clear();
}

// Clearing the learning clears the turn-downs for good: Undo of a commit made
// before it does not write back what that commit took out.
TEST_F(SessionTest, ZenzTurnDownNotBroughtBackByUndoAfterClear) {
  engine::ZenzRejectionStore& store = engine::ZenzRejectionStore::Instance();
  store.Clear();
  store.Add({kKataChange, kHasiChange});
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(kSegmentKeymap, &session);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);
  config::Config config = session.context().GetConfig();
  config.set_use_live_conversion(false);
  session.SetConfig(config);
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);

  commands::Command command;
  InsertCharacterChars("katagahasi", &session, &command);
  Segments mozc = KatagaHasi();
  for (size_t i = 0; i < 2; ++i) {
    mozc.mutable_conversion_segment(i)->move_candidate(1, 0);
  }
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
  ExpectCommitsOfSegments(converter.get());
  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  EXPECT_PREEDIT("方が橋", command);
  session_peer.zenz_rejection_withheld_().resize(1);
  session_peer.zenz_rejection_withheld_()[0].value = "肩が箸";
  session_peer.zenz_rejection_withheld_()[0].changes = KatagaHasiChanges();
  command.Clear();
  ASSERT_TRUE(SendKey("Right", &session, &command));
  command.Clear();
  // Space goes to the next candidate.
  ASSERT_TRUE(SendKey("Space", &session, &command));
  command.Clear();
  ASSERT_TRUE(SendKey("Enter", &session, &command));
  EXPECT_RESULT("方が箸", command);
  EXPECT_FALSE(store.Contains(kHasiChange));

  store.Clear();
  command.Clear();
  SetSendCommandCommand(commands::SessionCommand::UNDO, &command);
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_TRUE(command.output().has_deletion_range());
  EXPECT_FALSE(store.Contains(kKataChange));
  EXPECT_FALSE(store.Contains(kHasiChange));
  store.Clear();
}

// After the first segment, the commit of the rest decides on its changes.
TEST_F(SessionTest, ZenzFixTurnedDownInTheRestAfterAPartialCommit) {
  engine::ZenzRejectionStore& store = engine::ZenzRejectionStore::Instance();
  store.Clear();
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(kSegmentKeymap, &session);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);
  config::Config config = session.context().GetConfig();
  config.set_use_live_conversion(false);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterChars("katagahasi", &session, &command);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(KatagaHasi()), Return(true)));
    ExpectCommitsOfSegments(converter.get());
  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  session_peer.zenz_rejection_reverted_().emplace();
  session_peer.zenz_rejection_reverted_()->value = "方が橋";
  session_peer.zenz_rejection_reverted_()->changes = KatagaHasiChanges();
  command.Clear();
  ASSERT_TRUE(SendKey("Right", &session, &command));
  command.Clear();
  // Space goes to the next candidate.
  ASSERT_TRUE(SendKey("Space", &session, &command));
  command.Clear();
  ASSERT_TRUE(SendKey("Left", &session, &command));
  command.Clear();
  ASSERT_TRUE(SendKey("Shift Down", &session, &command));
  EXPECT_RESULT("肩が", command);
  EXPECT_FALSE(store.Contains(kKataChange));
  command.Clear();
  ASSERT_TRUE(SendKey("Enter", &session, &command));
  EXPECT_RESULT("橋", command);
  EXPECT_FALSE(store.Contains(kKataChange));
  EXPECT_TRUE(store.Contains(kHasiChange));
  store.Clear();
}

// A turn-down is taken back for the segments where the user chose the text
// Zenz's fix would have shown, and only for them.
TEST_F(SessionTest, ZenzTurnDownTakenBackBySegment) {
  engine::ZenzRejectionStore& store = engine::ZenzRejectionStore::Instance();
  store.Clear();
  store.Add({kKataChange, kHasiChange});
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(kSegmentKeymap, &session);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);
  config::Config config = session.context().GetConfig();
  config.set_use_live_conversion(false);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterChars("katagahasi", &session, &command);
  // Mozc's 方が橋 is shown: the fix was withheld.
  Segments mozc = KatagaHasi();
  for (size_t i = 0; i < 2; ++i) {
    Segment* segment = mozc.mutable_conversion_segment(i);
    segment->move_candidate(1, 0);
  }
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
  ExpectCommitsOfSegments(converter.get());
  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  EXPECT_PREEDIT("方が橋", command);
  session_peer.zenz_rejection_withheld_().resize(1);
  session_peer.zenz_rejection_withheld_()[0].value = "肩が箸";
  session_peer.zenz_rejection_withheld_()[0].changes = KatagaHasiChanges();
  // 箸 is chosen; 方 stays.
  command.Clear();
  ASSERT_TRUE(SendKey("Right", &session, &command));
  command.Clear();
  // Space goes to the next candidate.
  ASSERT_TRUE(SendKey("Space", &session, &command));
  command.Clear();
  ASSERT_TRUE(SendKey("Enter", &session, &command));
  EXPECT_RESULT("方が箸", command);
  EXPECT_TRUE(store.Contains(kKataChange));
  EXPECT_FALSE(store.Contains(kHasiChange));
  store.Clear();
}

// Escape goes back to the reading: committing it is no turn-down.
TEST_F(SessionTest, ZenzFixNotTurnedDownByTheReadingAfterEscape) {
  engine::ZenzRejectionStore& store = engine::ZenzRejectionStore::Instance();
  store.Clear();
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(kSegmentKeymap, &session);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);
  config::Config config = session.context().GetConfig();
  config.set_use_live_conversion(false);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  Segments mozc;
  SetAiueo(&mozc);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  session_peer.zenz_rejection_reverted_().emplace();
  session_peer.zenz_rejection_reverted_()->value = "あいうえお";
  session_peer.zenz_rejection_reverted_()->changes =
      engine::ZenzPlacedChangesBetween(
          {{"あいうえお", "あいうえお", "あいうえお", "あいうえお"}},
          {{"あいうえお", "愛うえお", "あいうえお", "愛うえお"}});
  command.Clear();
  ASSERT_TRUE(SendKey("Escape", &session, &command));
  ASSERT_EQ(session.context().state(), ImeContext::COMPOSITION);
  EXPECT_FALSE(session_peer.zenz_rejection_reverted_().has_value());
  command.Clear();
  ASSERT_TRUE(SendKey("Enter", &session, &command));
  EXPECT_RESULT("あいうえお", command);
  EXPECT_FALSE(
      store.Contains(engine::ZenzChange{"あいうえお", "あいうえお", "愛うえお"}));
  store.Clear();
}

// Ctrl+Delete's turn-down waits for the commit, segment by segment: Mozc's
// word committed in a segment turns that change down, and a segment changed
// back to Zenz's word does not.
TEST_F(SessionTest, ZenzLiveFixInTheConversionTurnedDownBySegment) {
  engine::ZenzRejectionStore& store = engine::ZenzRejectionStore::Instance();
  store.Clear();
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(kSegmentKeymap, &session);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);
  config::Config config = session.context().GetConfig();
  config.set_use_live_conversion(false);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterChars("katagahasi", &session, &command);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(KatagaHasi()), Return(true)));
  ExpectCommitsOfSegments(converter.get());
  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  EXPECT_PREEDIT("肩が箸", command);
  session_peer.zenz_rejection_reverted_().emplace();
  session_peer.zenz_rejection_reverted_()->value = "方が橋";
  session_peer.zenz_rejection_reverted_()->changes = KatagaHasiChanges();
  command.Clear();
  ASSERT_TRUE(SendKey("Space", &session, &command));
  command.Clear();
  ASSERT_TRUE(SendKey("Enter", &session, &command));
  EXPECT_RESULT("方が箸", command);
  EXPECT_TRUE(store.Contains(kKataChange));
  EXPECT_FALSE(store.Contains(kHasiChange));
  store.Clear();
}

// A fix made in two steps (方 → 型 → 肩) was turned down as Mozc's 方 → 肩:
// the second step is matched against Mozc's text too.
TEST_F(SessionTest, ZenzTurnDownMatchesAFixOfSeveralSteps) {
  engine::ZenzRejectionStore& store = engine::ZenzRejectionStore::Instance();
  store.Clear();
  store.Add({kKataChange});
  MockEngine engine;
  CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  const auto conversion = [](const char* kata, const char* kata_content) {
    engine::ConversionForCheck converted;
    converted.value = std::string(kata) + "橋";
    converted.segments = {{"かたが", kata, "かた", kata_content, "かたが"},
                          {"はし", "橋", "はし", "橋", "はし"}};
    return converted;
  };
  auto& pending = session_peer.pending_zenz_live_();
  pending.sentence_segments = {
      {"方が橋",
       {{"かたが", "方が", "かた", "方"}, {"はし", "橋", "はし", "橋"}}},
      {"型が橋",
       {{"かたが", "型が", "かた", "型"}, {"はし", "橋", "はし", "橋"}}}};
  EXPECT_FALSE(session_peer.TakeZenzFixUnlessTurnedDown(
      "型が橋", conversion("肩が", "肩"), &pending));
  ASSERT_EQ(pending.withheld.size(), 1);
  EXPECT_EQ(pending.withheld[0].value, "肩が橋");
  EXPECT_EQ(engine::ZenzChangesOf(pending.withheld[0].changes),
            std::vector<engine::ZenzChange>{kKataChange});
  // A step not turned down is taken.
  EXPECT_TRUE(session_peer.TakeZenzFixUnlessTurnedDown(
      "方が橋", conversion("型が", "型"), &pending));
  store.Clear();
}

// Ctrl+Delete reverted these changes in this composition: Zenz does not
// make them again while the text is typed on (the turn-down itself waits for
// the commit).
TEST_F(SessionTest, ZenzFixRevertedInTheCompositionIsNotMadeAgain) {
  engine::ZenzRejectionStore::Instance().Clear();
  MockEngine engine;
  CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  engine::ConversionForCheck converted;
  converted.value = "肩が橋";
  converted.segments = {{"かたが", "肩が", "かた", "肩", "かたが"},
                        {"はし", "橋", "はし", "橋", "はし"}};
  auto& pending = session_peer.pending_zenz_live_();
  pending.sentence_segments = {
      {"方が橋",
       {{"かたが", "方が", "かた", "方"}, {"はし", "橋", "はし", "橋"}}}};
  session_peer.zenz_reverted_changes_() = {kKataChange};
  EXPECT_FALSE(
      session_peer.TakeZenzFixUnlessTurnedDown("方が橋", converted, &pending));
  ASSERT_EQ(pending.withheld.size(), 1);
  // Another fix is made.
  session_peer.zenz_reverted_changes_() = {kHasiChange};
  pending.withheld.clear();
  EXPECT_TRUE(
      session_peer.TakeZenzFixUnlessTurnedDown("方が橋", converted, &pending));
}

// Space on Zenz's fix in the live text opens the candidates of the fix, as
// it does on any text: Space goes to the next candidate, Mozc's word.
// Committing it corrects this text only and turns nothing down.
TEST_F(SessionTest, ZenzLiveSpaceOnTheFixOpensItsCandidates) {
  engine::ZenzRejectionStore& store = engine::ZenzRejectionStore::Instance();
  store.Clear();
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer peer(session);
  InitSessionToPrecomposition(&session);
  config::Config config = session.context().GetConfig();
  config.set_session_keymap(config::Config::MACOS);
  config.set_use_live_conversion(false);
  session.SetConfig(config);
  session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));

  commands::Command command;
  InsertCharacterChars("katagahasi", &session, &command);
  Segments original = KatagaHasi();
  for (Segment& segment : original.conversion_segments()) {
    segment.move_candidate(1, 0);
  }
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(original), Return(true)));
  EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
      .WillRepeatedly([](const ConversionRequest&,
                         const SurfacePrefixConstraint& constraint,
                         Segments* segments, SurfacePrefixOutcome* outcome) {
        EXPECT_EQ(constraint.prefix, "肩が箸");
        *segments = KatagaHasi();
        *outcome = SurfacePrefixOutcome::kApplied;
        return true;
      });
  ExpectCommitsOfSegments(converter.get());
  config.set_use_live_conversion(true);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);

  // Keep the actual callback for 方が橋, then show Zenz's fix 肩が箸.
  command.Clear();
  ASSERT_TRUE(peer.MaybeStartLiveConversion(&command));
  ASSERT_EQ(peer.live_conversion_value_(), "方が橋");
  ASSERT_TRUE(command.output().has_callback());
  const auto delayed = command.output().callback().session_command();
  ASSERT_EQ(delayed.type(),
            commands::SessionCommand::APPLY_ZENZ_LIVE_CORRECTION);
  command.Clear();
  ASSERT_TRUE(peer.ShowZenzLiveFix("肩が箸", std::vector<size_t>(), &command));
  peer.zenz_live_changes_() = KatagaHasiChanges();
  EXPECT_PREEDIT("肩が箸", command);

  // Space opens the list of the fix, with the fix chosen: the text does not
  // change.  Mozc's 方が is in the list.
  command.Clear();
  ASSERT_TRUE(SendKey("Space", &session, &command));
  EXPECT_FALSE(peer.live_conversion_active_());
  EXPECT_FALSE(peer.HasVisibleZenzLiveCorrection());
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  ASSERT_TRUE(command.output().has_candidate_window());
  ASSERT_TRUE(command.output().candidate_window().has_focused_index());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
  EXPECT_PREEDIT("肩が箸", command);
  {
    std::vector<std::string> listed;
    for (const auto& c : command.output().candidate_window().candidate()) {
      listed.push_back(c.value());
    }
    EXPECT_THAT(listed, ::testing::Contains("方が"));
  }

  // The next Space goes to the next candidate, Mozc's.
  command.Clear();
  ASSERT_TRUE(SendKey("Space", &session, &command));
  ASSERT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 1);
  EXPECT_PREEDIT("方が箸", command);

  // A delayed callback cannot change the selected word or commit it.
  ASSERT_TRUE(SendZenzSessionCallback(&session, delayed, &command));
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("方が箸", command);
  ASSERT_TRUE(command.output().candidate_window().has_focused_index());
  EXPECT_EQ(command.output().candidate_window().focused_index(), 1);

  command.Clear();
  ASSERT_TRUE(SendKey("Enter", &session, &command));
  EXPECT_RESULT("方が箸", command);
  ASSERT_TRUE(SendZenzSessionCallback(&session, delayed, &command));
  EXPECT_FALSE(command.output().has_result());
  EXPECT_FALSE(command.output().has_preedit());
  EXPECT_FALSE(store.Contains(kKataChange));
  EXPECT_FALSE(store.Contains(kHasiChange));
  store.Clear();
}

// State × key, Zenz's fix on screen in the live text: Space, ↓, Shift+Space
// and ↑ make it the conversion and open its list with the fix chosen (the
// text does not change; Mozc's text is in the list).  When Mozc cannot write
// the fix, the fix stays shown as it is: no other text takes its place.
//
//   state                           key       result
//   fix shown                       each      the fix, 1st of its list
//   fix shown, Mozc cannot write it each      the fix stays, live goes on
//   the same, pressed again         each      Mozc's text, 1st of its list
//   list opened by the key          Space, ↓  the 2nd
//   list opened by the key          Shift+Space, ↑  the previous (the last)
TEST_F(SessionTest, ZenzLiveSpaceOrDownKeepsTheFixShown) {
  for (const bool writable : {true, false}) {
    for (const absl::string_view key : {"Space", "Down", "Shift Space", "Up"}) {
      const bool next = key == "Space" || key == "Down";
      SCOPED_TRACE(absl::StrCat("writable=", writable, " key=", key));
      engine::ZenzRejectionStore& store =
          engine::ZenzRejectionStore::Instance();
      store.Clear();
      MockEngine engine;
      std::shared_ptr<MockConverter> converter =
          CreateEngineConverterMock(&engine);
      Session session(engine);
      SessionTestPeer peer(session);
      InitSessionToPrecomposition(&session);
      config::Config config = session.context().GetConfig();
      config.set_session_keymap(config::Config::MACOS);
      config.set_use_live_conversion(false);
      session.SetConfig(config);
      session.SetKeyMapManager(
          std::make_shared<keymap::KeyMapManager>(config));

      // Mozc's conversion: 方が橋 first.
      Segments mozc = KatagaHasi();
      for (int i = 0; i < mozc.segments_size(); ++i) {
        Segment* segment = mozc.mutable_segment(i);
        const converter::Candidate first = segment->candidate(0);
        *segment->mutable_candidate(0) = segment->candidate(1);
        *segment->mutable_candidate(1) = first;
      }
      commands::Command command;
      InsertCharacterChars("katagahasi", &session, &command);
      EXPECT_CALL(*converter, StartConversion(_, _))
          .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
      EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
          .WillRepeatedly([&](const ConversionRequest&,
                              const SurfacePrefixConstraint& constraint,
                              Segments* segments,
                              SurfacePrefixOutcome* outcome) {
            EXPECT_EQ(constraint.prefix, "肩が箸");
            *segments = writable ? KatagaHasi() : mozc;
            *outcome = writable ? SurfacePrefixOutcome::kApplied
                                : SurfacePrefixOutcome::kNoPath;
            return true;
          });
      ExpectCommitsOfSegments(converter.get());
      command.Clear();
      ASSERT_TRUE(session.Convert(&command));
      config.set_use_live_conversion(true);
      session.SetConfig(config);

      peer.live_conversion_active_() = true;
      peer.live_conversion_key_() = "かたがはし";
      peer.live_conversion_preedit_() = "かたがはし";
      peer.live_conversion_value_() = "方が橋";
      peer.zenz_live_visible_generation_() = 1;
      peer.zenz_live_key_() = "かたがはし";
      peer.zenz_live_value_() = "肩が箸";
      peer.zenz_live_mozc_value_() = "方が橋";
      peer.zenz_live_changes_() = KatagaHasiChanges();

      command.Clear();
      ASSERT_TRUE(SendKey(key, &session, &command));
      EXPECT_TRUE(command.output().consumed());
      EXPECT_PREEDIT("肩が箸", command);
      if (!writable) {
        EXPECT_TRUE(peer.live_conversion_active_());
        EXPECT_TRUE(peer.HasVisibleZenzLiveCorrection());
        EXPECT_FALSE(command.output().has_candidate_window() &&
                     command.output().candidate_window().category() ==
                         commands::CONVERSION);
        // Pressed again, Mozc's list opens at its head: Space and ↓ never
        // stay without a list.
        command.Clear();
        ASSERT_TRUE(SendKey(key, &session, &command));
        EXPECT_FALSE(peer.live_conversion_active_());
        EXPECT_FALSE(peer.HasVisibleZenzLiveCorrection());
        ASSERT_TRUE(command.output().has_candidate_window());
        EXPECT_EQ(command.output().candidate_window().category(),
                  commands::CONVERSION);
        EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
        EXPECT_PREEDIT("方が橋", command);
        command.Clear();
        ASSERT_TRUE(SendKey(key, &session, &command));
        if (next) {
          EXPECT_EQ(command.output().candidate_window().focused_index(), 1);
        } else {
          EXPECT_NE(command.output().candidate_window().focused_index(), 0);
        }
        store.Clear();
        continue;
      }
      EXPECT_FALSE(peer.live_conversion_active_());
      ASSERT_TRUE(command.output().has_candidate_window());
      EXPECT_EQ(command.output().candidate_window().category(),
                commands::CONVERSION);
      EXPECT_EQ(command.output().candidate_window().focused_index(), 0);
      std::vector<std::string> listed;
      for (const auto& c : command.output().candidate_window().candidate()) {
        listed.push_back(c.value());
      }
      EXPECT_THAT(listed, ::testing::Contains("方が"));

      command.Clear();
      ASSERT_TRUE(SendKey(key, &session, &command));
      if (next) {
        EXPECT_EQ(command.output().candidate_window().focused_index(), 1);
        EXPECT_PREEDIT("方が箸", command);
      } else {
        EXPECT_NE(command.output().candidate_window().focused_index(), 0);
      }
      store.Clear();
    }
  }
}

// Ctrl+Delete on Zenz's fix in the live text, in every preset, brings back
// all of Mozc's text, and its commit turns all the changes down.  The live
// conversion goes on, and Zenz does not make the changes again while the
// text is typed on.
TEST_F(SessionTest, ZenzLiveCtrlDeleteRevertsInEveryPreset) {
  for (const config::Config::SessionKeymap kind :
       {config::Config::ATOK, config::Config::MSIME, config::Config::KOTOERI,
        config::Config::MOBILE, config::Config::CHROMEOS,
        config::Config::MACOS}) {
    SCOPED_TRACE(config::Config::SessionKeymap_Name(kind));
    engine::ZenzRejectionStore& store = engine::ZenzRejectionStore::Instance();
    store.Clear();
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);
    Session session(engine);
    config::Config config = session.context().GetConfig();
    config.set_session_keymap(kind);
    config.set_use_live_conversion(false);
    session.SetConfig(config);
    session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));
    InitSessionToConversionWithAiueo(&session, converter.get());
    config.set_use_live_conversion(true);
    session.SetConfig(config);

    SessionTestPeer peer(session);
    peer.live_conversion_active_() = true;
    peer.live_conversion_key_() = "あいうえお";
    peer.live_conversion_preedit_() = "あいうえお";
    peer.live_conversion_value_() = "あいうえお";
    peer.zenz_live_visible_generation_() = 1;
    peer.zenz_live_key_() = "あいうえお";
    peer.zenz_live_value_() = "愛上尾";
    peer.zenz_live_mozc_value_() = "あいうえお";
    peer.zenz_live_changes_() = engine::ZenzPlacedChangesBetween(
        {{"あいうえお", "あいうえお", "あいうえお", "あいうえお"}},
        {{"あいうえお", "愛上尾", "あいうえお", "愛上尾"}});
    const engine::ZenzChange change{"あいうえお", "あいうえお", "愛上尾"};

    commands::Command command;
    ASSERT_TRUE(SendKey("Ctrl Delete", &session, &command));
    EXPECT_TRUE(command.output().consumed());
    EXPECT_PREEDIT("あいうえお", command);
    EXPECT_FALSE(command.output().has_candidate_window());
    EXPECT_TRUE(peer.live_conversion_active_());
    EXPECT_THAT(peer.zenz_reverted_changes_(), ::testing::ElementsAre(change));
    // Mozc's text on screen is no fix: Ctrl+Delete is Mozc's again.
    EXPECT_FALSE(peer.HasVisibleZenzLiveCorrection());
    command.Clear();
    ASSERT_TRUE(SendKey("Enter", &session, &command));
    EXPECT_RESULT("あいうえお", command);
    EXPECT_TRUE(store.Contains(change));
    // Nothing waits after the commit.
    EXPECT_TRUE(peer.zenz_reverted_changes_().empty());
    store.Clear();
  }
}

// A custom table may still bind RevertZenzToMozc: it brings back all of
// Mozc's text, and its commit turns all the changes down.
TEST_F(SessionTest, ZenzLiveRevertTurnsDownTheWholeFix) {
  engine::ZenzRejectionStore& store = engine::ZenzRejectionStore::Instance();
  store.Clear();
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SetCustomKeymapForSession(
      "status\tkey\tcommand\n"
      "Conversion\tEnter\tCommit\n"
      "ZenzConversion\tSpace\tRevertZenzToMozc\n",
      &session);
  config::Config config = session.context().GetConfig();
  config.set_use_live_conversion(true);
  config::Config setup_config = config;
  setup_config.set_use_live_conversion(false);
  session.SetConfig(setup_config);
  InitSessionToConversionWithAiueo(&session, converter.get());
  session.SetConfig(config);

  SessionTestPeer peer(session);
  peer.live_conversion_active_() = true;
  peer.live_conversion_key_() = "あいうえお";
  peer.live_conversion_preedit_() = "あいうえお";
  peer.live_conversion_value_() = "あいうえお";
  peer.zenz_live_visible_generation_() = 1;
  peer.zenz_live_key_() = "あいうえお";
  peer.zenz_live_value_() = "愛上尾";
  peer.zenz_live_mozc_value_() = "あいうえお";
  peer.zenz_live_changes_() = engine::ZenzPlacedChangesBetween(
      {{"あいうえお", "あいうえお", "あいうえお", "あいうえお"}},
      {{"あいうえお", "愛上尾", "あいうえお", "愛上尾"}});
  const engine::ZenzChange change{"あいうえお", "あいうえお", "愛上尾"};

  commands::Command command;
  ASSERT_TRUE(SendKey("Space", &session, &command));
  EXPECT_PREEDIT("あいうえお", command);
  command.Clear();
  ASSERT_TRUE(SendKey("Enter", &session, &command));
  EXPECT_RESULT("あいうえお", command);
  EXPECT_TRUE(store.Contains(change));
  store.Clear();
}

// A held display belongs to a check: when the check is gone, so is it.
TEST_F(SessionTest, HeldLiveDisplayGoesWithTheCheck) {
  MockEngine engine;
  CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);
  session_peer.pending_zenz_live_().pending = true;
  session_peer.held_live_conversion_display_().emplace();
  session_peer.ClearZenzLiveCorrectionState();
  EXPECT_FALSE(session_peer.pending_zenz_live_().pending);
  EXPECT_FALSE(session_peer.held_live_conversion_display_().has_value());
}

// A reconversion that cannot convert leaves the selected text as it is, with
// Zenz or without; both convert with the text before the selection.
TEST_F(SessionTest, FailedReconversionLeavesTheSelection) {
  for (const bool zenz : {false, true}) {
    SCOPED_TRACE(zenz);
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);
    Session session(engine);
    SessionTestPeer session_peer(session);
    InitSessionToPrecomposition(&session);
    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(true);
    config.set_use_zenz_live_correction(zenz);
    session.SetConfig(config);

    Segments reverse;
    Segment* reverse_segment = reverse.add_segment();
    reverse_segment->set_key("あいうえお");
    converter::Candidate* reverse_candidate = reverse_segment->add_candidate();
    reverse_candidate->key = "あいうえお";
    reverse_candidate->value = "あいうえお";
    EXPECT_CALL(*converter, StartReverseConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<0>(reverse), Return(true)));
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillRepeatedly([](const ConversionRequest& request, Segments*) {
          EXPECT_EQ(request.context().preceding_text(), "前の文");
          return false;
        });
    if (zenz) {
      auto calls = std::make_shared<std::atomic<int>>(0);
      session_peer.zenz_live_corrector_() =
          std::make_unique<ZenzLiveCorrector>(
              std::make_unique<ZenzVerifyAnswerClient>(calls));
    }
    commands::Command command;
    SetupCommandForReverseConversion("あいうえお", command.mutable_input());
    command.mutable_input()->mutable_context()->set_preceding_text("前の文");
    session.SendCommand(&command);
    EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
    EXPECT_FALSE(command.output().has_preedit());
    EXPECT_TRUE(session.context().composer().Empty());
  }
}

// A reconversion reads before the selection only the text sent with it, never
// the context kept from where the user typed last.
TEST_F(SessionTest, ReconversionReadsOnlyTheSentPrecedingText) {
  for (const bool send_context : {false, true}) {
    SCOPED_TRACE(send_context);
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);
    Session session(engine);
    SessionTestPeer session_peer(session);
    InitSessionToPrecomposition(&session);
    session_peer.context_()->mutable_client_context()->set_preceding_text(
        "古い場所");

    Segments reverse;
    Segment* reverse_segment = reverse.add_segment();
    reverse_segment->set_key("あいうえお");
    converter::Candidate* reverse_candidate = reverse_segment->add_candidate();
    reverse_candidate->key = "あいうえお";
    reverse_candidate->value = "あいうえお";
    EXPECT_CALL(*converter, StartReverseConversion(_, _))
        .WillOnce(DoAll(SetArgPointee<0>(reverse), Return(true)));
    std::string preceding_text = "not converted";
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillOnce([&preceding_text](const ConversionRequest& request,
                                    Segments*) {
          preceding_text = request.context().preceding_text();
          return false;
        });

    commands::Command command;
    SetupCommandForReverseConversion("あいうえお", command.mutable_input());
    if (send_context) {
      command.mutable_input()->mutable_context()->set_preceding_text("前の文");
    }
    session.SendCommand(&command);
    EXPECT_EQ(preceding_text, send_context ? "前の文" : "");
  }
}

// Zenz reads before a reconversion only the text sent with it, not the last
// committed text, which is often the selected text itself.
TEST_F(SessionTest, ZenzReconversionDoesNotReadTheLastCommittedText) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  session.SetConfig(config);
  commands::Command command;
  InsertCharacterChars("kakiku", &session, &command);
  // The committed text stays as history, as the converter keeps it.
  EXPECT_CALL(*converter, FinishConversion(_, _))
      .WillRepeatedly([](const ConversionRequest&, Segments* segments) {
        for (Segment& segment : *segments) {
          segment.set_segment_type(Segment::HISTORY);
        }
      });
  command.Clear();
  session.Commit(&command);
  ASSERT_EQ(session.context().converter().GetHistoryValue(), "かきく");

  config.set_use_live_conversion(true);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);
  Segments reverse;
  Segment* reverse_segment = reverse.add_segment();
  reverse_segment->set_key("あいうえお");
  converter::Candidate* reverse_candidate = reverse_segment->add_candidate();
  reverse_candidate->key = "あいうえお";
  reverse_candidate->value = "あいうえお";
  EXPECT_CALL(*converter, StartReverseConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<0>(reverse), Return(true)));
  Segments mozc;
  SetAiueo(&mozc);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
  auto calls = std::make_shared<std::atomic<int>>(0);
  auto prompts = std::make_shared<ZenzVerifyAnswerClient::Prompts>();
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls, prompts));

  command.Clear();
  SetupCommandForReverseConversion("あいうえお", command.mutable_input());
  ASSERT_TRUE(session.SendCommand(&command));
  std::lock_guard<std::mutex> lock(prompts->mutex);
  ASSERT_FALSE(prompts->prompts.empty());
  for (const std::string& prompt : prompts->prompts) {
    EXPECT_THAT(prompt, Not(::testing::HasSubstr("かきく")));
  }
}

TEST_F(SessionTest, ZenzVerifyOnSpaceChecksInSecretModeWithoutTurnDowns) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(true);
  config.set_incognito_mode(true);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  Segments mozc;
  SetAiueo(&mozc);
  mozc.mutable_conversion_segment(0)->mutable_candidate(0)->content_value =
      "あいうえお";
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
  EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
      .WillRepeatedly([](const ConversionRequest&,
                         const SurfacePrefixConstraint& constraint,
                         Segments* segments, SurfacePrefixOutcome* outcome) {
        segments->clear_conversion_segments();
        Segment* segment = segments->add_segment();
        segment->set_key("あいうえお");
        converter::Candidate* candidate = segment->add_candidate();
        candidate->key = candidate->content_key = "あいうえお";
        candidate->value = candidate->content_value = "愛うえお";
        *outcome = SurfacePrefixOutcome::kApplied;
        return true;
      });
  auto calls = std::make_shared<std::atomic<int>>(0);
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  for (int i = 0; i < 200 && session.context().state() != ImeContext::CONVERSION;
       ++i) {
    std::this_thread::sleep_for(std::chrono::milliseconds(2));
    ASSERT_TRUE(command.output().has_callback());
    const commands::SessionCommand next =
        command.output().callback().session_command();
    ASSERT_TRUE(SendZenzSessionCallback(&session, next, &command));
  }
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_PREEDIT("愛うえお", command);
  // Secret mode neither writes nor reads the turned-down changes.
  EXPECT_FALSE(session_peer.zenz_rejection_reverted_().has_value());
  // Ctrl+Delete still brings back Mozc's text, for this text only.
  command.Clear();
  ASSERT_TRUE(SendKey("Ctrl Delete", &session, &command));
  EXPECT_PREEDIT("あいうえお", command);
  EXPECT_FALSE(session_peer.zenz_rejection_reverted_().has_value());
}

TEST_F(SessionTest, ZenzVerifyChecksTheReconversion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  // Reconversion is checked whatever the live conversion setting.
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);

  Segments reverse;
  Segment* reverse_segment = reverse.add_segment();
  reverse_segment->set_key("あいうえお");
  converter::Candidate* reverse_candidate = reverse_segment->add_candidate();
  reverse_candidate->key = "あいうえお";
  reverse_candidate->value = "あいうえお";
  EXPECT_CALL(*converter, StartReverseConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<0>(reverse), Return(true)));
  Segments mozc;
  SetAiueo(&mozc);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
  EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
      .WillRepeatedly([](const ConversionRequest&,
                         const SurfacePrefixConstraint& constraint,
                         Segments* segments, SurfacePrefixOutcome* outcome) {
        segments->clear_conversion_segments();
        Segment* segment = segments->add_segment();
        segment->set_key("あいうえお");
        converter::Candidate* candidate = segment->add_candidate();
        candidate->key = candidate->content_key = "あいうえお";
        candidate->value = candidate->content_value = "愛うえお";
        *outcome = SurfacePrefixOutcome::kApplied;
        return true;
      });
  auto calls = std::make_shared<std::atomic<int>>(0);
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls));

  commands::Command command;
  SetupCommandForReverseConversion("あいうえお", command.mutable_input());
  // The reconversion waits for the check and shows its result at once.
  ASSERT_TRUE(session.SendCommand(&command));
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_FALSE(command.output().has_callback());
  EXPECT_PREEDIT("愛うえお", command);
  EXPECT_TRUE(command.output().has_candidate_window());
  EXPECT_EQ(command.output().zenz_live_correction_debug(),
            "zenz_verify_space_fixed");
}

TEST_F(SessionTest, ZenzVerifyOnSpaceReadsTheReadingMozcFixed) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterChars("fuinki", &session, &command);
  // Mozc fixes the typed ふいんき to ふんいき.
  Segments mozc;
  Segment* segment = mozc.add_segment();
  segment->set_key("ふいんき");
  converter::Candidate* candidate = segment->add_candidate();
  candidate->key = candidate->content_key = "ふんいき";
  candidate->value = candidate->content_value = "雰囲気";
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
  auto calls = std::make_shared<std::atomic<int>>(0);
  auto prompts = std::make_shared<ZenzVerifyAnswerClient::Prompts>();
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls, prompts));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  for (int i = 0; i < 200 && session.context().state() != ImeContext::CONVERSION;
       ++i) {
    std::this_thread::sleep_for(std::chrono::milliseconds(2));
    ASSERT_TRUE(command.output().has_callback());
    const commands::SessionCommand next =
        command.output().callback().session_command();
    ASSERT_TRUE(SendZenzSessionCallback(&session, next, &command));
  }
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_PREEDIT("雰囲気", command);
  std::lock_guard<std::mutex> lock(prompts->mutex);
  ASSERT_FALSE(prompts->prompts.empty());
  EXPECT_NE(prompts->prompts.front().find("フンイキ"), std::string::npos);
  EXPECT_EQ(prompts->prompts.front().find("フインキ"), std::string::npos);
}

TEST_F(SessionTest, ZenzVerifyOnSpaceKeyWhileWaitingActsOnConversion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(
          SetArgPointee<1>(OneSegment("あいうえお", "藍上尾")), Return(true)));
  auto calls = std::make_shared<std::atomic<int>>(0);
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  ASSERT_TRUE(command.output().has_callback());
  const commands::SessionCommand waiting =
      command.output().callback().session_command();
  // Enter while waiting commits Space's conversion, Mozc's: a fast Space and
  // Enter does what it did without Zenz.
  command.Clear();
  command.mutable_input()->mutable_key()->set_special_key(
      commands::KeyEvent::ENTER);
  ASSERT_TRUE(session.SendKey(&command));
  EXPECT_EQ(command.output().result().value(), "藍上尾");
  // The late callback changes nothing.
  ASSERT_TRUE(SendZenzSessionCallback(&session, waiting, &command));
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
}

TEST_F(SessionTest, ZenzVerifyOnSpaceSubmitWhileWaitingCommitsTheConversion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(
          SetArgPointee<1>(OneSegment("あいうえお", "藍上尾")), Return(true)));
  auto calls = std::make_shared<std::atomic<int>>(0);
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  ASSERT_TRUE(command.output().has_callback());
  const commands::SessionCommand waiting =
      command.output().callback().session_command();
  // A click elsewhere commits Space's conversion, as with live conversion
  // on: it waits for the check (Mozc's text stands here) and commits it.
  command.Clear();
  command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
  command.mutable_input()->mutable_command()->set_type(
      commands::SessionCommand::SUBMIT);
  ASSERT_TRUE(session.SendCommand(&command));
  EXPECT_EQ(command.output().result().value(), "藍上尾");
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  // The late callback changes nothing and asks for no other.
  command.Clear();
  ASSERT_TRUE(SendZenzSessionCallback(&session, waiting, &command));
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
  EXPECT_FALSE(command.output().has_result());
  EXPECT_FALSE(command.output().has_callback());
}

// An operation that waits for the check and itself gives no text still
// shows what the check's end settled, so that the screen does not wait for
// the check's timer.  (No key or command of the session gives no text in the
// conversion today; this keeps the guard.)
TEST_F(SessionTest, ZenzCheckSettledTextShownWhenOperationGivesNone) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  Segments mozc;
  SetAiueo(&mozc);
  mozc.mutable_conversion_segment(0)->mutable_candidate(0)->content_value =
      "あいうえお";
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
  EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
      .WillRepeatedly([](const ConversionRequest&,
                         const SurfacePrefixConstraint&, Segments* segments,
                         SurfacePrefixOutcome* outcome) {
        segments->clear_conversion_segments();
        Segment* segment = segments->add_segment();
        segment->set_key("あいうえお");
        converter::Candidate* candidate = segment->add_candidate();
        candidate->key = candidate->content_key = "あいうえお";
        candidate->value = candidate->content_value = "愛うえお";
        *outcome = SurfacePrefixOutcome::kApplied;
        return true;
      });
  auto calls = std::make_shared<std::atomic<int>>(0);
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  ASSERT_TRUE(session_peer.pending_zenz_live_().pending);
  // The wait, as an operation does it, keeps what the check's end shows.
  session_peer.SettleZenzCheck(nullptr);
  EXPECT_FALSE(session_peer.pending_zenz_live_().pending);
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  ASSERT_TRUE(session_peer.settled_zenz_check_output_().has_value());
  const std::optional<commands::Output> settled =
      session_peer.settled_zenz_check_output_();

  // An operation that gave nothing: the settled conversion is given.
  command.Clear();
  command.mutable_output()->set_consumed(true);
  session_peer.OutputSettledZenzCheckIfNone(&command);
  EXPECT_TRUE(command.output().consumed());
  EXPECT_FALSE(command.output().has_result());
  EXPECT_PREEDIT("愛うえお", command);
  EXPECT_FALSE(command.output().has_callback());
  EXPECT_FALSE(session_peer.settled_zenz_check_output_().has_value());

  // An operation that gave its own text keeps it.
  session_peer.settled_zenz_check_output_() = settled;
  command.Clear();
  command.mutable_output()->mutable_preedit()->add_segment()->set_value(
      "あいうえお");
  session_peer.OutputSettledZenzCheckIfNone(&command);
  EXPECT_PREEDIT("あいうえお", command);
}

// Under the Mac's Secure Event Input the client sends the context as a
// password field's (Context.input_field_type), not SWITCH_INPUT_FIELD_TYPE.
// Zenz does nothing there: no check with live conversion on or off or on
// reconversion, no turn-down read or written.  Mozc's own
// input (the composer's field type, live conversion) is as before.
TEST_F(SessionTest, ZenzDoesNothingInPasswordContext) {
  enum class Scene { kLive, kSpace, kReconversion };
  for (const Scene scene : {Scene::kLive, Scene::kSpace, Scene::kReconversion}) {
    SCOPED_TRACE(static_cast<int>(scene));
    engine::ZenzRejectionStore::Instance().Clear();
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);
    Session session(engine);
    SessionTestPeer session_peer(session);
    InitSessionToPrecomposition(&session);
    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(scene == Scene::kLive);
    config.set_use_zenz_live_correction(true);
    session.SetConfig(config);
    Segments mozc;
    SetAiueo(&mozc);
    mozc.mutable_conversion_segment(0)->mutable_candidate(0)->content_value =
        "あいうえお";
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
    EXPECT_CALL(*converter, StartReverseConversion(_, _))
        .WillRepeatedly(DoAll(SetArgPointee<0>(mozc), Return(true)));
    auto calls = std::make_shared<std::atomic<int>>(0);
    session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
        std::make_unique<ZenzVerifyAnswerClient>(calls));

    commands::Command command;
    const auto set_password = [&command]() {
      command.mutable_input()->mutable_context()->set_input_field_type(
          commands::Context::PASSWORD);
      command.mutable_input()->mutable_context()->set_preceding_text(
          "前の文");
    };
    if (scene == Scene::kReconversion) {
      SetupCommandForReverseConversion("あいうえお", command.mutable_input());
      set_password();
      session.SendCommand(&command);
    } else {
      for (const char c : std::string("aiueo")) {
        command.Clear();
        command.mutable_input()->set_type(commands::Input::SEND_KEY);
        command.mutable_input()->mutable_key()->set_key_code(c);
        command.mutable_input()->mutable_key()->set_key_string(
            std::string(1, c));
        set_password();
        ASSERT_TRUE(session.SendKey(&command));
      }
      if (scene == Scene::kSpace) {
        command.Clear();
        command.mutable_input()->set_type(commands::Input::SEND_KEY);
        command.mutable_input()->mutable_key()->set_special_key(
            commands::KeyEvent::SPACE);
        set_password();
        ASSERT_TRUE(session.SendKey(&command));
      }
    }
    // Mozc's input as before: the composer is not made a password field,
    // and live conversion shows Mozc's text.
    EXPECT_NE(session.context().composer().GetInputFieldType(),
              commands::Context::PASSWORD);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
    if (scene == Scene::kLive) {
      EXPECT_TRUE(session_peer.live_conversion_active_());
    }
    // No check, nor its timer.
    EXPECT_FALSE(session_peer.pending_zenz_live_().pending);
    EXPECT_FALSE(command.output().has_callback());
    EXPECT_EQ(calls->load(), 0);
    // A turn-down kept from before is not written by the commit of Mozc's
    // text there.
    const engine::ZenzChange change{"あい", "あい", "愛"};
    session_peer.zenz_rejection_reverted_().emplace();
    session_peer.zenz_rejection_reverted_()->value = "あいうえお";
    session_peer.zenz_rejection_reverted_()->changes.push_back(
        {change, 0, 6});
    command.Clear();
    command.mutable_input()->set_type(commands::Input::SEND_KEY);
    command.mutable_input()->mutable_key()->set_special_key(
        commands::KeyEvent::ENTER);
    set_password();
    ASSERT_TRUE(session.SendKey(&command));
    EXPECT_EQ(command.output().result().value(), "あいうえお");
    EXPECT_FALSE(engine::ZenzRejectionStore::Instance().Contains(change));
    EXPECT_EQ(calls->load(), 0);
  }
  engine::ZenzRejectionStore::Instance().Clear();
}

// A check begun before the client says the field is a password's is dropped.
TEST_F(SessionTest, ZenzCheckDroppedWhenContextBecomesPassword) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);
  Segments mozc;
  SetAiueo(&mozc);
  mozc.mutable_conversion_segment(0)->mutable_candidate(0)->content_value =
      "あいうえお";
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
  EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
      .WillRepeatedly([](const ConversionRequest&,
                         const SurfacePrefixConstraint&, Segments* segments,
                         SurfacePrefixOutcome* outcome) {
        segments->clear_conversion_segments();
        Segment* segment = segments->add_segment();
        segment->set_key("あいうえお");
        converter::Candidate* candidate = segment->add_candidate();
        candidate->key = candidate->content_key = "あいうえお";
        candidate->value = candidate->content_value = "愛うえお";
        *outcome = SurfacePrefixOutcome::kApplied;
        return true;
      });
  auto calls = std::make_shared<std::atomic<int>>(0);
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls));

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  ASSERT_TRUE(session_peer.pending_zenz_live_().pending);
  // Enter would wait for the check and commit Zenz's fix; in the password
  // field it commits Mozc's text at once.
  command.Clear();
  command.mutable_input()->set_type(commands::Input::SEND_KEY);
  command.mutable_input()->mutable_key()->set_special_key(
      commands::KeyEvent::ENTER);
  command.mutable_input()->mutable_context()->set_input_field_type(
      commands::Context::PASSWORD);
  ASSERT_TRUE(session.SendKey(&command));
  EXPECT_EQ(command.output().result().value(), "あいうえお");
  EXPECT_FALSE(session_peer.pending_zenz_live_().pending);
}

// The field turns a password's while the live text is checked and the
// display before it is held: Enter commits the held display, which is what
// was shown, not Mozc's new text nobody saw.
TEST_F(SessionTest, ZenzPasswordEnterCommitsTheHeldDisplay) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);
  // Mozc's text of あいうえお differs from the one before it.
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly([](const ConversionRequest& request, Segments* segments) {
        segments->InitForConvert(request.key());
        AddCandidate(request.key(),
                     request.key() == "あいうえお" ? "アイウエオ"
                                                   : request.key(),
                     segments->mutable_conversion_segment(0));
        return true;
      });
  auto calls = std::make_shared<std::atomic<int>>(0);
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls));

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  ASSERT_TRUE(session_peer.pending_zenz_live_().pending);
  ASSERT_TRUE(session_peer.held_live_conversion_display_().has_value());
  std::string shown;
  for (const auto& segment : command.output().preedit().segment()) {
    shown += segment.value();
  }
  ASSERT_FALSE(shown.empty());
  ASSERT_NE(shown, "アイウエオ");

  command.Clear();
  command.mutable_input()->set_type(commands::Input::SEND_KEY);
  command.mutable_input()->mutable_key()->set_special_key(
      commands::KeyEvent::ENTER);
  command.mutable_input()->mutable_context()->set_input_field_type(
      commands::Context::PASSWORD);
  ASSERT_TRUE(session.SendKey(&command));
  EXPECT_EQ(command.output().result().value(), shown);
  EXPECT_FALSE(session_peer.pending_zenz_live_().pending);
  EXPECT_FALSE(session_peer.held_live_conversion_display_().has_value());
}

// A reconversion waits for its check within the command: no key comes
// between the selection and the checked conversion, even when Zenz takes a
// while to answer.
TEST_F(SessionTest, ZenzReconversionCheckIsWaitedForWithinTheCommand) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);

  Segments reverse;
  Segment* reverse_segment = reverse.add_segment();
  reverse_segment->set_key("あいうえお");
  converter::Candidate* reverse_candidate = reverse_segment->add_candidate();
  reverse_candidate->key = "あいうえお";
  reverse_candidate->value = "あいうえお";
  EXPECT_CALL(*converter, StartReverseConversion(_, _))
      .WillOnce(DoAll(SetArgPointee<0>(reverse), Return(true)));
  Segments mozc;
  SetAiueo(&mozc);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
  EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
      .WillRepeatedly([](const ConversionRequest&,
                         const SurfacePrefixConstraint&, Segments* segments,
                         SurfacePrefixOutcome* outcome) {
        segments->clear_conversion_segments();
        Segment* segment = segments->add_segment();
        segment->set_key("あいうえお");
        converter::Candidate* candidate = segment->add_candidate();
        candidate->key = candidate->content_key = "あいうえお";
        candidate->value = candidate->content_value = "愛うえお";
        *outcome = SurfacePrefixOutcome::kApplied;
        return true;
      });
  auto calls = std::make_shared<std::atomic<int>>(0);
  // Zenz answers after 30 ms, within Space's wait.
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls, nullptr,
                                               absl::Milliseconds(30)));

  commands::Command command;
  SetupCommandForReverseConversion("あいうえお", command.mutable_input());
  const absl::Time began = absl::Now();
  ASSERT_TRUE(session.SendCommand(&command));
  // The command returned only after the answer: the check is over, nothing
  // is left for a later key or timer, and the checked text is shown.
  EXPECT_GE(absl::Now() - began, absl::Milliseconds(30));
  EXPECT_GE(calls->load(), 1);
  EXPECT_FALSE(session_peer.pending_zenz_live_().pending);
  EXPECT_FALSE(command.output().has_callback());
  EXPECT_FALSE(command.output().zenz_live_correction_pending());
  ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_PREEDIT("愛うえお", command);
  // The next key acts on that conversion.
  command.Clear();
  command.mutable_input()->set_type(commands::Input::SEND_KEY);
  command.mutable_input()->mutable_key()->set_special_key(
      commands::KeyEvent::ENTER);
  ASSERT_TRUE(session.SendKey(&command));
  EXPECT_EQ(command.output().result().value(), "愛うえお");
}

// Disabling corrections or live conversion invalidates the pending answer.
// Until a redraw, Enter and direct punctuation still commit the text shown.
TEST_F(SessionTest, ZenzCheckDroppedWhenTheSettingIsTurnedOff) {
  enum class Setting { kZenz, kLive };
  enum class Action { kEnter, kPunctuation };
  struct Case {
    Setting disable;
    bool fix_shown;
    Action action;
  };
  const Case cases[] = {
      {Setting::kZenz, false, Action::kEnter},
      {Setting::kZenz, true, Action::kEnter},
      {Setting::kZenz, true, Action::kPunctuation},
      {Setting::kLive, false, Action::kEnter},
      {Setting::kLive, true, Action::kEnter},
      {Setting::kLive, true, Action::kPunctuation},
  };
  for (const auto& [disable, fix_shown, action] : cases) {
    SCOPED_TRACE(absl::StrCat("disable=", static_cast<int>(disable),
                              " fixed=", fix_shown,
                              " action=", static_cast<int>(action)));
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);
    Session session(engine);
    SessionTestPeer session_peer(session);
    InitSessionToPrecomposition(&session);
    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(true);
    config.set_use_zenz_live_correction(true);
    if (action == Action::kPunctuation) {
      config.set_use_auto_conversion(false);
      config.set_use_direct_commit(true);
      config.set_direct_commit_key(config::Config::DIRECT_COMMIT_KUTEN);
    }
    session.SetConfig(config);
    Segments mozc;
    SetAiueo(&mozc);
    mozc.mutable_conversion_segment(0)->mutable_candidate(0)->content_value =
        "あいうえお";
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
    EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
        .WillRepeatedly([](const ConversionRequest&,
                           const SurfacePrefixConstraint&, Segments* segments,
                           SurfacePrefixOutcome* outcome) {
          segments->clear_conversion_segments();
          Segment* segment = segments->add_segment();
          segment->set_key("あいうえお");
          converter::Candidate* candidate = segment->add_candidate();
          candidate->key = candidate->content_key = "あいうえお";
          candidate->value = candidate->content_value = "愛うえお";
          *outcome = SurfacePrefixOutcome::kApplied;
          return true;
        });
    auto calls = std::make_shared<std::atomic<int>>(0);
    session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
        std::make_unique<ZenzVerifyAnswerClient>(calls));

    commands::Command command;
    InsertCharacterChars("aiueo", &session, &command);
    ASSERT_TRUE(session_peer.pending_zenz_live_().pending);
    if (fix_shown) {
      for (int i = 0; i < 100 && command.output().has_callback(); ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(2));
        const commands::SessionCommand next =
            command.output().callback().session_command();
        ASSERT_TRUE(SendZenzSessionCallback(&session, next, &command));
      }
      ASSERT_EQ(session_peer.zenz_live_value_(), "愛うえお");
      ASSERT_EQ(GetComposition(command), "愛うえお");
      ASSERT_EQ(session_peer.live_conversion_value_(), "あいうえお");
      session_peer.zenz_rejection_reverted_().emplace();
      session_peer.zenz_rejection_withheld_().emplace_back();
    }
    ASSERT_TRUE(command.output().has_callback() || fix_shown);
    const commands::SessionCommand old_callback =
        command.output().callback().session_command();

    if (disable == Setting::kLive) {
      config.set_use_live_conversion(false);
    } else {
      config.set_use_zenz_live_correction(false);
    }
    session.SetConfig(config);
    EXPECT_FALSE(session_peer.pending_zenz_live_().pending);
    EXPECT_TRUE(session_peer.zenz_live_value_().empty());
    if (fix_shown && disable == Setting::kZenz) {
      EXPECT_FALSE(session_peer.zenz_rejection_reverted_().has_value());
      EXPECT_TRUE(session_peer.zenz_rejection_withheld_().empty());
    }
    if (disable == Setting::kLive) {
      EXPECT_FALSE(session_peer.live_conversion_active_());
      EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
    }

    // The old check's answer, if it still comes, shows Mozc's text.
    if (!fix_shown && disable == Setting::kZenz) {
      std::this_thread::sleep_for(std::chrono::milliseconds(20));
      ASSERT_TRUE(SendZenzSessionCallback(&session, old_callback, &command));
      EXPECT_FALSE(command.output().has_callback());
    } else if (disable == Setting::kLive || action == Action::kEnter) {
      // GET_STATUS redraws nothing: the fix stays on screen.
      ASSERT_TRUE(SendCommand(commands::SessionCommand::GET_STATUS, &session,
                              &command));
      EXPECT_FALSE(command.output().has_preedit());
    }
    EXPECT_TRUE(session_peer.zenz_live_value_().empty());
    command.Clear();
    if (action == Action::kPunctuation) {
      EXPECT_CALL(*converter, FinishConversion(_, _)).Times(0);
      InsertCharacterString("。", ".", &session, &command);
      EXPECT_RESULT_AND_KEY("愛うえお。", "あいうえお。", command);
      EXPECT_FALSE(command.output().has_preedit());
      EXPECT_FALSE(session_peer.pending_direct_commit_learning_().pending);
      EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
      continue;
    }
    command.mutable_input()->set_type(commands::Input::SEND_KEY);
    command.mutable_input()->mutable_key()->set_special_key(
        commands::KeyEvent::ENTER);
    ASSERT_TRUE(session.SendKey(&command));
    // Enter commits what is on screen: the fix while nothing redrew it,
    // Mozc's text once the old answer's output showed it.
    EXPECT_EQ(command.output().result().value(),
              fix_shown ? "愛うえお" : "あいうえお");
  }
}

// Turned off while Space waits for Zenz's check, the check is dropped and the
// reading stays for the next Space.
TEST_F(SessionTest, ZenzVerifyOnSpaceDroppedWhenZenzIsTurnedOff) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  Segments mozc;
  SetAiueo(&mozc);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
  EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
      .Times(0);
  auto calls = std::make_shared<std::atomic<int>>(0);
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  ASSERT_TRUE(session_peer.pending_zenz_live_().space);
  ASSERT_TRUE(command.output().has_callback());
  const commands::SessionCommand old_callback =
      command.output().callback().session_command();

  config.set_use_zenz_live_correction(false);
  session.SetConfig(config);
  EXPECT_FALSE(session_peer.pending_zenz_live_().pending);
  std::this_thread::sleep_for(std::chrono::milliseconds(20));
  ASSERT_TRUE(SendZenzSessionCallback(&session, old_callback, &command));
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  EXPECT_FALSE(command.output().has_callback());

  // The next Space converts with Mozc alone.
  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_FALSE(session_peer.pending_zenz_live_().pending);
}

// In an app that suppresses live conversion, saving another setting does not
// change live conversion as it works: Space's check goes on.
TEST_F(SessionTest, ZenzVerifyOnSpaceKeptWhenAnotherSettingIsSavedInSuppressedApp) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);
  commands::Capability capability;
  capability.set_suppress_live_conversion(true);
  session.set_client_capability(capability);
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_auto_conversion(false);
  config.set_use_live_conversion(true);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  Segments mozc;
  SetAiueo(&mozc);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
  auto calls = std::make_shared<std::atomic<int>>(0);
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  ASSERT_TRUE(session_peer.pending_zenz_live_().space);

  config.set_suggestions_size(config.suggestions_size() + 1);
  session.SetConfig(config);
  EXPECT_TRUE(session_peer.pending_zenz_live_().pending);
  EXPECT_TRUE(session_peer.pending_zenz_live_().space);
}

TEST_F(SessionTest, ZenzVerifyOnSpaceOtherCommandWhileWaitingActsOnConversion) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(
          SetArgPointee<1>(OneSegment("あいうえお", "藍上尾")), Return(true)));
  auto calls = std::make_shared<std::atomic<int>>(0);
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzVerifyAnswerClient>(calls));

  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  ASSERT_TRUE(command.output().has_callback());
  const commands::SessionCommand waiting =
      command.output().callback().session_command();
  // A command that acts on the conversion, as a key does, finds Mozc's.
  command.Clear();
  command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
  command.mutable_input()->mutable_command()->set_type(
      commands::SessionCommand::CONVERT_NEXT_PAGE);
  session.SendCommand(&command);
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  command.Clear();
  ASSERT_TRUE(SendZenzSessionCallback(&session, waiting, &command));
  EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
  EXPECT_FALSE(command.output().has_callback());
  command.Clear();
  command.mutable_input()->mutable_key()->set_special_key(
      commands::KeyEvent::ENTER);
  ASSERT_TRUE(session.SendKey(&command));
  EXPECT_EQ(command.output().result().value(), "藍上尾");
}
// While Zenz checks, an operation that acts on the conversion waits for the
// check; one that changes the reading or leaves the conversion acts on what
// is shown.  The same rule with live conversion on (the live text is being
// checked) and off (Space's conversion is being checked).  Mozc writes
// あいうえお; Zenz fixes it to 愛うえお.  Every state meets every operation:
// what is committed, what is shown, whether the check goes on, and what may
// be turned down.
TEST_F(SessionTest, ZenzCheckStateByOperationTable) {
  enum class Check {
    kLive,       // The live text is being checked.
    kLiveFixed,  // Zenz's fix is shown, and the live text is checked again.
    kLiveFixedNoPath,  // Zenz's fix is shown; Mozc cannot write it.
    kSpace,      // Space's conversion is being checked (live conversion off).
    // The live text is being checked; the fix comes while the operation
    // waits, and Mozc cannot write it.
    kLiveNoPath,
    // Space's check is over and the fix is shown as the conversion (live
    // conversion off).
    kSpaceShown,
    // The live text is being checked, and the operation says the field is a
    // password's.
    kPassword,
    // Zenz's fix is shown, and the operation says the field is a password's.
    kPasswordFixed,
    // The display before the live text is held while it is checked; the
    // check ends with no fix while the operation waits (Mozc's text stands).
    kLiveNoFix,
    // Zenz's fix is shown, and SetConfig() turned Zenz off before the
    // operation (the screen still shows the fix).
    kConfigZenzOff,
    // Zenz's fix is shown, and SetConfig() turned live conversion off before
    // the operation (the screen still shows the fix).
    kConfigLiveOff,
  };
  constexpr Check kChecks[] = {
      Check::kLive,          Check::kLiveFixed,     Check::kLiveFixedNoPath,
      Check::kSpace,         Check::kLiveNoPath,    Check::kSpaceShown,
      Check::kPassword,      Check::kPasswordFixed, Check::kLiveNoFix,
      Check::kConfigZenzOff, Check::kConfigLiveOff};
  enum class Op {
    kEnter,
    kShiftLetter,       // Commits first, then types the letter.
    kImeOffKey,
    kIndirectImeOff,    // A key that says the IME is off (activated=false).
    kRightArrow,
    kEscape,
    kBackspace,
    kLetter,
    kSpace,             // Plain Space.
    kInsertSpaceKey,    // Ctrl+Space: a half-width space (MS-IME).
    kTab,               // Prediction.
    kDown,              // The next candidate, by a key other than Space.
    kUp,                // The previous candidate.
    kCommitFirstSegment,
    kModeKey,           // The input mode by a key (Eisu).
    kF6,                // The kana forms and the alphabet of the reading.
    kF7,
    kF8,
    kF9,
    kF10,
    kModeCommand,       // The input mode by SWITCH_COMPOSITION_MODE.
    kSubmitCommand,     // A click elsewhere, the app losing focus.
    kTurnOffCommand,    // The IME turned off from the menu.
    kTurnOnCommand,
    kRevertCommand,
    kCommitRawText,
    kSubmitCandidate,   // A click on the list.
    kSelectCandidate,
    kNextPageCommand,   // CONVERT_NEXT_PAGE.
    kPinCandidate,
    kSwitchFieldType,   // SWITCH_INPUT_FIELD_TYPE to a normal field.
    kUndo,
    kConvertReverse,
    kCtrlDelete,        // Brings back Mozc's text from the fix shown.
    kCount,
  };
  struct Want {
    // The text committed, or empty.
    std::string committed;
    // The text shown afterwards, or empty for none.
    std::string shown;
    // The check goes on afterwards.
    bool checking = false;
    // Ctrl+Delete brought back Mozc's text from Zenz's fix: committed, it
    // turns the fix down.
    bool turn_down = false;
    // The candidate list is shown.
    bool list = false;
  };
  // What every state does with an operation.
  // Space's check is over and its fix is shown as the conversion: an
  // ordinary conversion, whose fix may be turned down.
  const auto space_shown_want = [](const Op op) -> Want {
    const std::string fixed = "愛うえお";
    switch (op) {
      case Op::kEnter:
      case Op::kImeOffKey:
      case Op::kSubmitCommand:
      case Op::kTurnOffCommand:
      case Op::kCommitFirstSegment:
        return {fixed, ""};
      case Op::kShiftLetter:
        return {fixed, "A"};
      case Op::kInsertSpaceKey:
        return {fixed + " ", ""};
      case Op::kLetter:
        return {fixed, "k"};
      // The list's commit: the fix, the first candidate.
      case Op::kSubmitCandidate:
        return {fixed, ""};
      case Op::kRevertCommand:
        return {"", ""};
      case Op::kCommitRawText:
        return {"aiueo", ""};
      // Nothing shown by them; the conversion stays.
      case Op::kIndirectImeOff:
      case Op::kTurnOnCommand:
        return {"", ""};
      // The next candidate after the fix, which was seen.
      case Op::kDown:
      case Op::kSpace:
        return {"", "あいうえお", false};
      // The previous one: the last of the list, Mozc's.
      case Op::kUp:
        return {"", "あいうえお", false};
      case Op::kTab:
        return {"", "あいうえお"};
      // The kana forms: the fix may still be turned down by the commit.
      case Op::kF6:
      case Op::kF7:
      case Op::kF8:
      case Op::kF9:
      case Op::kF10:
        return {"", "あいうえお"};
      case Op::kEscape:
        return {"", "あいうえお"};
      // The last character of the reading goes.
      case Op::kBackspace:
        return {"", "あいうえ"};
      default:
        return {"", fixed};
    }
  };
  // The field turned a password's: Zenz is dropped.  A commit by the same
  // operation commits what was shown (`on_screen`); the others act on
  // Mozc's text, and nothing is checked.
  const auto password_want = [](const std::string& on_screen,
                                 const Op op) -> Want {
    const std::string mozc = "あいうえお";
    switch (op) {
      case Op::kEnter:
      case Op::kImeOffKey:
      case Op::kSubmitCommand:
      case Op::kTurnOffCommand:
      case Op::kCommitFirstSegment:
        return {on_screen, ""};
      case Op::kShiftLetter:
        return {on_screen, "A"};
      case Op::kInsertSpaceKey:
        return {on_screen + " ", ""};
      case Op::kIndirectImeOff:
      case Op::kRevertCommand:
        return {"", ""};
      case Op::kCommitRawText:
        return {"aiueo", ""};
      // Space, ↓ and ↑: Mozc's text, with its list at its head (also when
      // the fix stood in its place: Zenz gives nothing in the field).
      case Op::kDown:
      case Op::kUp:
      case Op::kSpace:
        return {"", mozc, false};
      case Op::kF6:
      case Op::kF7:
      case Op::kF8:
      case Op::kF9:
      case Op::kF10:
        return {"", "アイウエオ"};
      // Backspace: nothing is converted on screen while the reading is cut.
      case Op::kBackspace:
        return {"", "あいうえ"};
      // Mozc's live text of the new reading (the mock converter gives
      // あいうえお for every reading).
      case Op::kLetter:
        return {"", mozc};
      // The client's own commands give no text.
      case Op::kTurnOnCommand:
        return {"", ""};
      // The field is a normal one again: Zenz goes on as before.
      case Op::kSwitchFieldType:
        return {"", on_screen, true};
      default:
        return {"", mozc};
    }
  };
  // Zenz or live conversion was turned off while the fix was shown: as the
  // password field, a commit by the next operation commits the fix still on
  // screen; the others act on Mozc's text, and nothing is checked.
  const auto config_want = [](const bool live, const Op op) -> Want {
    const std::string fixed = "愛うえお";
    const std::string mozc = "あいうえお";
    switch (op) {
      case Op::kEnter:
      case Op::kImeOffKey:
      case Op::kSubmitCommand:
      case Op::kTurnOffCommand:
        return {fixed, ""};
      case Op::kCommitFirstSegment:
        // With live conversion off, Ctrl+↓ in the composition commits
        // nothing; the kana are shown.
        if (!live) return {"", mozc};
        return {fixed, ""};
      case Op::kShiftLetter:
        if (!live) return {"", mozc + "A"};
        return {fixed, "A"};
      // With live conversion off, Ctrl+Space puts a space in the
      // composition.
      case Op::kInsertSpaceKey:
        if (!live) return {"", mozc + " "};
        return {fixed + " ", ""};
      case Op::kIndirectImeOff:
      case Op::kRevertCommand:
        return {"", ""};
      case Op::kCommitRawText:
        return {"aiueo", ""};
      default:
        break;
    }
    if (live) {
      // Mozc's live text: the mock converter gives あいうえお for every
      // reading.
      switch (op) {
        // Space, ↓ and ↑: Mozc's text, never seen, with its list at its
        // head.
        case Op::kDown:
        case Op::kUp:
        case Op::kSpace:
          return {"", mozc, false};
        case Op::kF6:
        case Op::kF7:
        case Op::kF8:
        case Op::kF9:
        case Op::kF10:
          return {"", "アイウエオ"};
        case Op::kTurnOnCommand:
            return {"", ""};
        // Nothing is converted on screen while the reading is cut.
        case Op::kBackspace:
          return {"", "あいうえ"};
        default:
          return {"", mozc};
      }
    }
    // The composition's kana, as typed.
    switch (op) {
      // A click on a list that is not on screen gives no text.
      case Op::kEscape:
      case Op::kSubmitCandidate:
      case Op::kTurnOnCommand:
        return {"", ""};
      // Space's check of the kana begins.
      case Op::kSpace:
        return {"", mozc, true};
      case Op::kF6:
        return {"", mozc};
      case Op::kF7:
        return {"", "アイウエオ"};
      case Op::kF8:
        return {"", "ｱｲｳｴｵ"};
      case Op::kF9:
        return {"", "ａｉｕｅｏ"};
      case Op::kF10:
        return {"", "aiueo"};
      case Op::kBackspace:
        return {"", "あいうえ"};
      case Op::kLetter:
        return {"", mozc + "k"};
      default:
        return {"", mozc};
    }
  };
  // The general states.
  std::function<Want(Check, Op)> checked_want;
  const auto want_for = [&](const Check check, const Op op) -> Want {
    if (op == Op::kCtrlDelete) {
      // Zenz's fix on screen: Mozc's text instead, kept to be turned down.
      // Zenz checks nothing more in this text until it is typed on.
      if (check == Check::kLiveFixed || check == Check::kLiveFixedNoPath ||
          check == Check::kSpaceShown) {
        return {"", "あいうえお", false, true};
      }
      // Space's check ends while Ctrl+Delete waits: its fix was not seen,
      // and is shown as it is, neither brought back nor turned down.
      if (check == Check::kSpace) return {"", "愛うえお"};
      // No fix on screen (the check is dropped), or no turn-down (the
      // password field, Zenz or live conversion turned off): Mozc's
      // Ctrl+Delete, on the text Mozc shows.
      return {"", "あいうえお"};
    }
    if (check == Check::kSpaceShown) return space_shown_want(op);
    if (check == Check::kPassword) return password_want("あいうえお", op);
    if (check == Check::kPasswordFixed) return password_want("愛うえお", op);
    if (check == Check::kConfigZenzOff) return config_want(true, op);
    if (check == Check::kConfigLiveOff) return config_want(false, op);
    if (check == Check::kLiveNoFix) {
      // As kLive, but the check ends with Mozc's text: it stands where the
      // fix would, and nothing is kept to be turned down.  Space and ↓ show
      // it, not seen yet, as the conversion with its list at its head.
      Want want = checked_want(Check::kLive, op);
      const auto mozc_text = [](std::string text) {
        for (size_t at = text.find("愛"); at != std::string::npos;
             at = text.find("愛")) {
          text.replace(at, std::string("愛").size(), "あい");
        }
        return text;
      };
      want.committed = mozc_text(want.committed);
      want.shown = mozc_text(want.shown);
      want.turn_down = false;
      return want;
    }
    return checked_want(check, op);
  };
  checked_want = [&](const Check check, const Op op) -> Want {
    const bool live = check != Check::kSpace;
    const bool no_path = check == Check::kLiveFixedNoPath;
    // Zenz's fix, which Zenz checked.
    const std::string fixed = "愛うえお";
    // What is on screen before the operation, and stays where the operation
    // leaves the live text as it is: Mozc's live text while it is checked,
    // the fix once it is shown, the kana while Space waits.
    const std::string on_screen =
        check == Check::kLive || check == Check::kSpace ||
                check == Check::kLiveNoPath
            ? "あいうえお"
            : fixed;
    // The check goes on where the live text stays (not after a fix Mozc
    // cannot write: nothing is checked then).
    const bool goes_on = live && !no_path;
    switch (op) {
      // Commits: after the check, the text Zenz checked, also when Mozc
      // cannot write it (the first segment then commits all of it, as Enter).
      case Op::kEnter:
      case Op::kImeOffKey:
      case Op::kSubmitCommand:
      case Op::kTurnOffCommand:
      case Op::kCommitFirstSegment:
        return {fixed, ""};
      case Op::kShiftLetter:
        return {fixed, "A"};
      case Op::kInsertSpaceKey:
        return {fixed + " ", ""};
      // Mozc's indirect IME off drops the key's output (as upstream Mozc):
      // nothing is shown or committed by this key.
      case Op::kIndirectImeOff:
        return {"", ""};
      // Moves in the conversion: after the check, on the fix, which may be
      // turned down; with no path, on Mozc's live text, which Zenz checked.
      case Op::kRightArrow:
      case Op::kModeKey:
      case Op::kNextPageCommand:
        if (no_path || check == Check::kLiveNoPath) return {"", "あいうえお"};
        return {"", fixed};
      // Space, ↓ and ↑ (the next or the previous candidate) on the live
      // text open its list with it chosen, and move no candidate: it is the
      // first Space's conversion.  After the check, the fix (seen:
      // kLiveFixed, or the check's end not yet seen: kLive) is the
      // conversion, the first of its list.  A fix Mozc cannot write
      // (kLiveFixedNoPath, kLiveNoPath) is shown as it is.  On Space's
      // conversion (kSpace) the key is a second one: it goes on in the
      // list, to Mozc's text.  (Without a fix, or with Zenz dropped: see
      // want_for.)
      case Op::kDown:
      case Op::kUp:
      case Op::kSpace:
        if (no_path || check == Check::kLiveNoPath) return {"", fixed};
        if (check == Check::kSpace) return {"", "あいうえお", false};
        return {"", fixed, false};
      // The kana forms of the reading.  The mock converter gives one form
      // for all of them.
      case Op::kF6:
      case Op::kF7:
      case Op::kF8:
      case Op::kF9:
      case Op::kF10:
        return {"", live ? "アイウエオ" : "あいうえお"};
      // Leave the conversion.
      case Op::kEscape:
        return {"", "あいうえお"};
      case Op::kRevertCommand:
        return {"", ""};
      case Op::kCommitRawText:
        return {"aiueo", ""};
      // Cut the reading: the check is dropped, and nothing is converted or
      // checked while the reading is cut (the kana left are shown).  With
      // live conversion off the key cuts Space's conversion the same way.
      case Op::kBackspace:
        return {"", "あいうえ"};
      case Op::kLetter:
        if (!live) return {fixed, "k"};
        return {"", on_screen + "k", true};
      // A click on a list that is not on screen: nothing changes.  (Space's
      // check is dropped; the list's commit gives no text.)
      case Op::kSubmitCandidate:
        if (!live) return {"", ""};
        return {"", on_screen, goes_on};
      case Op::kSelectCandidate:
        return {"", on_screen, goes_on};
      // Prediction and reconversion leave the live text shown.
      case Op::kTab:
      case Op::kConvertReverse:
        return {"", on_screen, goes_on};
      // The client's own commands give no text while Space waits.
      case Op::kTurnOnCommand:
        return {"", live ? on_screen : "", !no_path};
      // The rest leave the text as it is shown, and the check goes on.
      case Op::kModeCommand:
      case Op::kPinCandidate:
      case Op::kSwitchFieldType:
      case Op::kUndo:
        return {"", on_screen, !no_path};
      case Op::kCount:
        break;
    }
    return {};
  };
  for (const Check check : kChecks) {
    for (int op_index = 0; op_index < static_cast<int>(Op::kCount);
         ++op_index) {
      const Op op = static_cast<Op>(op_index);
      SCOPED_TRACE(absl::StrCat("check=", static_cast<int>(check),
                                " op=", op_index));
      const Want want = want_for(check, op);
      engine::ZenzRejectionStore::Instance().Clear();
      MockEngine engine;
      std::shared_ptr<MockConverter> converter =
          CreateEngineConverterMock(&engine);
      Session session(engine);
      SessionTestPeer session_peer(session);
      InitSessionToPrecomposition(&session);
      config::Config config;
      config::ConfigHandler::GetDefaultConfig(&config);
      const bool live = check != Check::kSpace && check != Check::kSpaceShown;
      config.set_use_live_conversion(live);
      config.set_use_zenz_live_correction(true);
      config.set_shift_key_mode_switch(config::Config::ASCII_INPUT_MODE);
      // Keys: ↓ is the next candidate on the macOS keymap; Eisu, Ctrl+↓
      // (the first segment) and Ctrl+Space (a half-width space) on
      // MS-IME's.
      if (op == Op::kDown || op == Op::kUp) {
        config.set_session_keymap(config::Config::MACOS);
      } else if (op == Op::kModeKey || op == Op::kCommitFirstSegment ||
                 op == Op::kInsertSpaceKey) {
        config.set_session_keymap(config::Config::MSIME);
      }
      session.SetConfig(config);
      session.SetKeyMapManager(
          std::make_shared<keymap::KeyMapManager>(config));
      Segments mozc;
      SetAiueo(&mozc);
      mozc.mutable_conversion_segment(0)->mutable_candidate(0)->content_value =
          "あいうえお";
      EXPECT_CALL(*converter, StartConversion(_, _))
          .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
      // Mozc writes the fix, except (kLiveFixedNoPath) when the fix shown is
      // made a conversion.
      auto writes_fix = std::make_shared<bool>(true);
      // (kLiveNoPath) Zenz's check writes the fix, the conversion does not.
      auto only_check_writes_fix = std::make_shared<bool>(false);
      EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
          .WillRepeatedly([writes_fix, only_check_writes_fix](
                              const ConversionRequest& request,
                              const SurfacePrefixConstraint&,
                              Segments* segments,
                              SurfacePrefixOutcome* outcome) {
            if (!*writes_fix ||
                (*only_check_writes_fix &&
                 !request.options().without_side_effects)) {
              *outcome = SurfacePrefixOutcome::kNoPath;
              return true;
            }
            segments->clear_conversion_segments();
            Segment* segment = segments->add_segment();
            segment->set_key("あいうえお");
            converter::Candidate* candidate = segment->add_candidate();
            candidate->key = candidate->content_key = "あいうえお";
            candidate->value = candidate->content_value = "愛うえお";
            candidate = segment->add_candidate();
            candidate->key = candidate->content_key = "あいうえお";
            candidate->value = candidate->content_value = "あいうえお";
            *outcome = SurfacePrefixOutcome::kApplied;
            return true;
          });
      auto calls = std::make_shared<std::atomic<int>>(0);
      auto agrees = std::make_shared<std::atomic<bool>>(false);
      session_peer.zenz_live_corrector_() =
          std::make_unique<ZenzLiveCorrector>(
              std::make_unique<ZenzVerifyAnswerClient>(
                  calls, nullptr, absl::ZeroDuration(), agrees));

      commands::Command command;
      InsertCharacterChars("aiueo", &session, &command);
      if (check == Check::kLiveNoFix) {
        // The display before the live text is held while it is checked.
        ASSERT_TRUE(session_peer.held_live_conversion_display_().has_value());
        agrees->store(true);
      }
      if (check == Check::kSpace || check == Check::kSpaceShown) {
        command.Clear();
        ASSERT_TRUE(session.Convert(&command));
      }
      if (check == Check::kSpaceShown) {
        // The check's timer until the conversion is shown.
        for (int i = 0;
             i < 200 && session.context().state() != ImeContext::CONVERSION;
             ++i) {
          std::this_thread::sleep_for(std::chrono::milliseconds(2));
          ASSERT_TRUE(command.output().has_callback());
          const commands::SessionCommand next =
              command.output().callback().session_command();
          ASSERT_TRUE(SendZenzSessionCallback(&session, next, &command));
        }
        ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
        ASSERT_FALSE(session_peer.pending_zenz_live_().pending);
        ASSERT_TRUE(session_peer.zenz_space_fix_().has_value());
      }
      const bool config_off =
          check == Check::kConfigZenzOff || check == Check::kConfigLiveOff;
      if (check == Check::kLiveFixed || check == Check::kLiveFixedNoPath ||
          check == Check::kPasswordFixed || config_off) {
        // The check's timer until the fix is shown.
        for (int i = 0; i < 100 && command.output().has_callback(); ++i) {
          std::this_thread::sleep_for(std::chrono::milliseconds(2));
          const commands::SessionCommand next =
              command.output().callback().session_command();
          ASSERT_TRUE(SendZenzSessionCallback(&session, next, &command));
        }
        ASSERT_EQ(session_peer.zenz_live_value_(), "愛うえお");
        *writes_fix = check != Check::kLiveFixedNoPath;
        if (check == Check::kLiveFixed || check == Check::kPasswordFixed ||
            config_off) {
          command.Clear();
          ASSERT_TRUE(session_peer.MaybeScheduleZenzLiveCorrection(&command));
        }
      }
      if (check != Check::kLiveFixedNoPath && check != Check::kSpaceShown) {
        ASSERT_TRUE(session_peer.pending_zenz_live_().pending);
      }
      if (config_off) {
        // Its output is not shown: the screen keeps the fix.
        config::Config changed = config;
        if (check == Check::kConfigZenzOff) {
          changed.set_use_zenz_live_correction(false);
        } else {
          changed.set_use_live_conversion(false);
        }
        session.SetConfig(changed);
        ASSERT_FALSE(session_peer.pending_zenz_live_().pending);
      }
      if (check == Check::kLiveNoPath) {
        // The fix comes while the operation waits; Mozc cannot write it.
        *only_check_writes_fix = true;
      }

      if (op == Op::kDown || op == Op::kUp ||
          op == Op::kCommitFirstSegment) {
        // No suggestion list, whose keys ↓ and Ctrl+↓ would be.
        session_peer.live_conversion_suggestion_candidate_window_().Clear();
      }
      const std::vector<engine::ZenzPlacedChange> changes_before =
          session_peer.zenz_live_changes_();
      command.Clear();
      if (check == Check::kPassword || check == Check::kPasswordFixed) {
        command.mutable_input()->mutable_context()->set_input_field_type(
            commands::Context::PASSWORD);
      }
      auto send_key = [&](commands::KeyEvent::SpecialKey key) {
        command.mutable_input()->set_type(commands::Input::SEND_KEY);
        command.mutable_input()->mutable_key()->set_special_key(key);
        return session.SendKey(&command);
      };
      auto send_command = [&](commands::SessionCommand::CommandType type) {
        command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
        command.mutable_input()->mutable_command()->set_type(type);
        return session.SendCommand(&command);
      };
      switch (op) {
        case Op::kEnter:
          ASSERT_TRUE(send_key(commands::KeyEvent::ENTER));
          break;
        case Op::kShiftLetter:
          command.mutable_input()->set_type(commands::Input::SEND_KEY);
          command.mutable_input()->mutable_key()->set_key_code('A');
          ASSERT_TRUE(session.SendKey(&command));
          break;
        case Op::kImeOffKey:
          ASSERT_TRUE(send_key(commands::KeyEvent::OFF));
          break;
        case Op::kIndirectImeOff:
          command.mutable_input()->mutable_key()->set_activated(false);
          send_key(commands::KeyEvent::ENTER);
          break;
        case Op::kRightArrow:
          ASSERT_TRUE(send_key(commands::KeyEvent::RIGHT));
          break;
        case Op::kEscape:
          ASSERT_TRUE(send_key(commands::KeyEvent::ESCAPE));
          break;
        case Op::kBackspace:
          ASSERT_TRUE(send_key(commands::KeyEvent::BACKSPACE));
          break;
        case Op::kLetter:
          command.mutable_input()->set_type(commands::Input::SEND_KEY);
          command.mutable_input()->mutable_key()->set_key_code('k');
          ASSERT_TRUE(session.SendKey(&command));
          break;
        case Op::kSpace:
          ASSERT_TRUE(send_key(commands::KeyEvent::SPACE));
          break;
        case Op::kInsertSpaceKey:
          command.mutable_input()->mutable_key()->add_modifier_keys(
              commands::KeyEvent::CTRL);
          ASSERT_TRUE(send_key(commands::KeyEvent::SPACE));
          break;
        case Op::kTab:
          ASSERT_TRUE(send_key(commands::KeyEvent::TAB));
          break;
        case Op::kDown:
          ASSERT_TRUE(send_key(commands::KeyEvent::DOWN));
          break;
        case Op::kUp:
          ASSERT_TRUE(send_key(commands::KeyEvent::UP));
          break;
        case Op::kCommitFirstSegment:
          command.mutable_input()->mutable_key()->add_modifier_keys(
              commands::KeyEvent::CTRL);
          ASSERT_TRUE(send_key(commands::KeyEvent::DOWN));
          break;
        case Op::kModeKey:
          ASSERT_TRUE(send_key(commands::KeyEvent::EISU));
          break;
        case Op::kF6:
          ASSERT_TRUE(send_key(commands::KeyEvent::F6));
          break;
        case Op::kF7:
          ASSERT_TRUE(send_key(commands::KeyEvent::F7));
          break;
        case Op::kF8:
          ASSERT_TRUE(send_key(commands::KeyEvent::F8));
          break;
        case Op::kF9:
          ASSERT_TRUE(send_key(commands::KeyEvent::F9));
          break;
        case Op::kF10:
          ASSERT_TRUE(send_key(commands::KeyEvent::F10));
          break;
        case Op::kModeCommand:
          command.mutable_input()->mutable_command()->set_composition_mode(
              commands::HALF_ASCII);
          ASSERT_TRUE(
              send_command(commands::SessionCommand::SWITCH_COMPOSITION_MODE));
          break;
        case Op::kSubmitCommand:
          ASSERT_TRUE(send_command(commands::SessionCommand::SUBMIT));
          break;
        case Op::kTurnOffCommand:
          ASSERT_TRUE(send_command(commands::SessionCommand::TURN_OFF_IME));
          break;
        case Op::kTurnOnCommand:
          send_command(commands::SessionCommand::TURN_ON_IME);
          break;
        case Op::kRevertCommand:
          ASSERT_TRUE(send_command(commands::SessionCommand::REVERT));
          break;
        case Op::kCommitRawText:
          EXPECT_TRUE(send_command(commands::SessionCommand::COMMIT_RAW_TEXT));
          break;
        case Op::kSubmitCandidate:
          command.mutable_input()->mutable_command()->set_id(0);
          send_command(commands::SessionCommand::SUBMIT_CANDIDATE);
          break;
        case Op::kSelectCandidate:
          command.mutable_input()->mutable_command()->set_id(0);
          send_command(commands::SessionCommand::SELECT_CANDIDATE);
          break;
        case Op::kNextPageCommand:
          send_command(commands::SessionCommand::CONVERT_NEXT_PAGE);
          break;
        case Op::kPinCandidate:
          command.mutable_input()->mutable_command()->set_id(0);
          command.mutable_input()->mutable_command()->set_text("あいうえお");
          command.mutable_input()->mutable_command()->set_pin_reading(
              "あいうえお");
          send_command(commands::SessionCommand::PIN_CANDIDATE);
          break;
        case Op::kSwitchFieldType:
          command.mutable_input()->mutable_context()->set_input_field_type(
              commands::Context::NORMAL);
          ASSERT_TRUE(
              send_command(commands::SessionCommand::SWITCH_INPUT_FIELD_TYPE));
          break;
        case Op::kUndo:
          ASSERT_TRUE(send_command(commands::SessionCommand::UNDO));
          break;
        case Op::kConvertReverse:
          command.mutable_input()->mutable_command()->set_text("藍");
          ASSERT_TRUE(send_command(commands::SessionCommand::CONVERT_REVERSE));
          break;
        case Op::kCtrlDelete:
          command.mutable_input()->mutable_key()->add_modifier_keys(
              commands::KeyEvent::CTRL);
          send_key(commands::KeyEvent::DEL);
          break;
        case Op::kCount:
          break;
      }
      std::string shown;
      for (const auto& segment : command.output().preedit().segment()) {
        shown += segment.value();
      }
      EXPECT_EQ(command.output().result().value(), want.committed);
      EXPECT_EQ(shown, want.shown);
      EXPECT_EQ(session_peer.pending_zenz_live_().pending, want.checking);
      if (want.list) {
        EXPECT_TRUE(command.output().has_candidate_window());
      }
      if (op == Op::kCtrlDelete && want.turn_down) {
        // Mozc's text is shown as a conversion, with no list.
        EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
        EXPECT_FALSE(command.output().has_candidate_window());
      }
      // The turn-down memory: only Ctrl+Delete on a fix on screen keeps it
      // to be turned down, and nothing is written by these operations alone.
      EXPECT_EQ(session_peer.zenz_rejection_reverted_().has_value(),
                want.turn_down);
      if (session_peer.zenz_rejection_reverted_().has_value()) {
        EXPECT_EQ(session_peer.zenz_rejection_reverted_()->value,
                  "あいうえお");
      }
      std::vector<engine::ZenzChange> changes;
      for (const engine::ZenzPlacedChange& placed :
           session_peer.zenz_rejection_reverted_().has_value()
               ? session_peer.zenz_rejection_reverted_()->changes
               : changes_before) {
        changes.push_back(placed.change);
      }
      EXPECT_FALSE(
          engine::ZenzRejectionStore::Instance().ContainsAny(changes));

      // A kind of characters chosen, also while the check ran: Space goes
      // on in the list, as anywhere.
      if ((op == Op::kF6 || op == Op::kF7) &&
          session.context().state() == ImeContext::CONVERSION) {
        command.Clear();
        ASSERT_TRUE(SendKey("Space", &session, &command));
        EXPECT_TRUE(command.output().has_candidate_window());
      }
    }
  }
  engine::ZenzRejectionStore::Instance().Clear();
}

// What Zenz may not change in Space's conversion: the user's words and the
// names of people and organizations; a system place name is not protected.
// Zenz would write 愛 for the あ of あいうえお.
TEST_F(SessionTest, ZenzVerifyProtectsUsersWordsAndNamesNotPlaces) {
  enum class Mark { kNone, kUserWord, kPlaceName, kPersonName };
  struct Case {
    Mark mark;
    const char* want;
  };
  const Case kCases[] = {
      {Mark::kNone, "愛うえお"},
      {Mark::kUserWord, "あいうえお"},
      {Mark::kPlaceName, "愛うえお"},
      {Mark::kPersonName, "あいうえお"},
  };
  for (const Case& test_case : kCases) {
    SCOPED_TRACE(static_cast<int>(test_case.mark));
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);
    Session session(engine);
    SessionTestPeer session_peer(session);
    InitSessionToPrecomposition(&session);
    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(false);
    config.set_use_zenz_live_correction(true);
    session.SetConfig(config);

    Segments mozc;
    Segment* segment = mozc.add_segment();
    segment->set_key("あいうえお");
    converter::Candidate* candidate = segment->add_candidate();
    candidate->key = candidate->content_key = "あいうえお";
    candidate->value = candidate->content_value = "あいうえお";
    if (test_case.mark == Mark::kUserWord) {
      candidate->attributes = converter::Attribute::USER_DICTIONARY;
    } else if (test_case.mark != Mark::kNone) {
      converter::ProperNounSpan name;
      name.key = name.value = "あいうえお";
      name.token_readings = {"あいうえお"};
      name.is_geographic_name = test_case.mark == Mark::kPlaceName;
      name.verified_personal_full_name = test_case.mark == Mark::kPersonName;
      candidate->proper_noun_spans.push_back(name);
    }
    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
    EXPECT_CALL(*converter, StartConversionWithSurfacePrefix(_, _, _, _))
        .WillRepeatedly([](const ConversionRequest&,
                           const SurfacePrefixConstraint&, Segments* segments,
                           SurfacePrefixOutcome* outcome) {
          segments->clear_conversion_segments();
          Segment* segment = segments->add_segment();
          segment->set_key("あいうえお");
          converter::Candidate* candidate = segment->add_candidate();
          candidate->key = candidate->content_key = "あいうえお";
          candidate->value = candidate->content_value = "愛うえお";
          *outcome = SurfacePrefixOutcome::kApplied;
          return true;
        });
    auto calls = std::make_shared<std::atomic<int>>(0);
    session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
        std::make_unique<ZenzVerifyAnswerClient>(calls));

    commands::Command command;
    InsertCharacterChars("aiueo", &session, &command);
    command.Clear();
    ASSERT_TRUE(session.Convert(&command));
    // Enter waits for the check and commits what it gives.
    command.Clear();
    command.mutable_input()->mutable_key()->set_special_key(
        commands::KeyEvent::ENTER);
    ASSERT_TRUE(session.SendKey(&command));
    EXPECT_EQ(command.output().result().value(), test_case.want);
  }
}

// Enter while the live text is checked waits for the check, but not past
// the held display's limit: then Mozc's text is committed.
TEST_F(SessionTest, ZenzCheckWaitEndsAtItsLimit) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);
  Segments mozc;
  SetAiueo(&mozc);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
  // Zenz does not answer in time.
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<BlockingZenzClient>());

  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  ASSERT_TRUE(session_peer.pending_zenz_live_().pending);
  command.Clear();
  command.mutable_input()->mutable_key()->set_special_key(
      commands::KeyEvent::ENTER);
  const absl::Time began = absl::Now();
  ASSERT_TRUE(session.SendKey(&command));
  EXPECT_LE(absl::Now() - began, absl::Milliseconds(1000));
  EXPECT_EQ(command.output().result().value(), "あいうえお");
  EXPECT_FALSE(session_peer.pending_zenz_live_().pending);
}

// A client whose scorer refuses checks while `refuses` holds.
class ZenzRefusingVerifyClient final : public ZenzClient {
 public:
  ZenzRefusingVerifyClient(std::shared_ptr<std::atomic<int>> calls,
                           std::shared_ptr<std::atomic<bool>> refuses)
      : answer_(std::move(calls)), refuses_(std::move(refuses)) {}

  bool IsAvailable() const override { return true; }
  bool RefusesVerify() override { return refuses_->load(); }
  ZenzLiveResponse Convert(const ZenzLiveRequest& request) override {
    return answer_.Convert(request);
  }

 private:
  ZenzVerifyAnswerClient answer_;
  std::shared_ptr<std::atomic<bool>> refuses_;
};

// A scorer that did not answer checks is not asked while it serves, and is
// asked again once the client sees it replaced.
TEST_F(SessionTest, ZenzVerifyUnsupportedIsAskedAgainWhenScorerIsReplaced) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);
  SetLongLiveConversion(&session_peer, 1);
  auto calls = std::make_shared<std::atomic<int>>(0);
  auto refuses = std::make_shared<std::atomic<bool>>(true);
  session_peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
      std::make_unique<ZenzRefusingVerifyClient>(calls, refuses));
  const ZenzLiveCorrector* corrector =
      session_peer.zenz_live_corrector_().get();

  // The refusing scorer still serves: not asked, however long ago.
  session_peer.zenz_verify_unsupported_() = true;
  commands::Command command;
  EXPECT_FALSE(session_peer.MaybeScheduleZenzLiveCorrection(&command));
  EXPECT_TRUE(session_peer.zenz_verify_unsupported_());
  EXPECT_FALSE(session_peer.pending_zenz_live_().pending);

  // Replaced: asked again, with the same client.
  refuses->store(false);
  command.Clear();
  EXPECT_TRUE(session_peer.MaybeScheduleZenzLiveCorrection(&command));
  EXPECT_FALSE(session_peer.zenz_verify_unsupported_());
  EXPECT_TRUE(session_peer.pending_zenz_live_().pending);
  EXPECT_EQ(session_peer.zenz_live_corrector_().get(), corrector);
}

TEST_F(SessionTest, ZenzVerifyOnSpaceIsNotUsedInPasswordFields) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);
  SwitchInputFieldType(commands::Context::PASSWORD, &session);
  commands::Command command;
  InsertCharacterChars("aiueo", &session, &command);
  ASSERT_EQ(session.context().composer().GetInputFieldType(),
            commands::Context::PASSWORD);
  if (session.context().state() != ImeContext::COMPOSITION) {
    GTEST_SKIP() << "password fields do not compose";
  }
  Segments mozc;
  SetAiueo(&mozc);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(mozc), Return(true)));
  command.Clear();
  ASSERT_TRUE(session.Convert(&command));
  EXPECT_FALSE(command.output().zenz_live_correction_pending());
}

TEST_F(SessionTest, ZenzKeyLongerThanTheLimitIsNotSent) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer session_peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);

  // 195 characters: more than one check carries (192).
  SetLongLiveConversion(&session_peer, 39);

  commands::Command command;
  EXPECT_FALSE(session_peer.MaybeScheduleZenzLiveCorrection(&command));
  EXPECT_EQ(command.output().zenz_live_correction_debug(),
            "skipped_key_privacy_key_too_long");
  EXPECT_FALSE(session_peer.pending_zenz_live_().pending);
}

// Regression test using the real engine and production dictionary.
// Covers explicit Enter commits and implicit commits on the next keypress.
TEST_F(SessionTest, SelectedDateNextKeyCommitPreservesParticleContext) {
  for (bool automatic_commit : {true, false}) {
    // mode 2 models a client that reports the still-uncommitted left text
    // on the same key that commits the selected date.  Explicit Enter has
    // already finished the commit, so this is tested for next-key only.
    for (int next_context_mode : {0, 1, 2}) {
      if (!automatic_commit && next_context_mode == 2) {
        continue;
      }
      for (bool enable_followon_live_conversion : {false, true}) {
        SCOPED_TRACE(absl::StrCat("auto=", automatic_commit,
                                  " next_context_mode=", next_context_mode,
                                  " live=", enable_followon_live_conversion));
        std::unique_ptr<Engine> real_engine = EngineFactory::Create().value();
        ASSERT_TRUE(real_engine);
        real_engine->ClearUserHistory();
        real_engine->ClearUserPrediction();
        real_engine->Wait();
        Session session(*real_engine);
        InitSessionToPrecomposition(&session);

        config::Config config;
        config::ConfigHandler::GetDefaultConfig(&config);
        config.set_session_keymap(config::Config::MSIME);
        config.set_use_live_conversion(false);
        config.set_use_zenz_live_correction(false);
        config.set_use_auto_conversion(false);
        config.set_use_direct_commit(false);
        config.set_show_candidate_window_on_initial_conversion(true);
        session.SetConfig(config);
        session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));

        commands::Context before_date;
        before_date.set_preceding_text("前文。");
        commands::Command command;
        InsertCharacterCharsWithContext("kyou", before_date, &session,
                                        &command);
        ASSERT_EQ(session.context().composer().GetQueryForConversion(),
                  "きょう");
        command.Clear();
        ASSERT_TRUE(session.Convert(&command));
        ASSERT_TRUE(command.output().has_candidate_window())
            << command.output().DebugString();

        bool found_date = false;
        int selected_id = 0;
        std::string selected_date;
        for (const auto& candidate :
             command.output().candidate_window().candidate()) {
          const std::string& surface = candidate.value();
          if (surface.size() >= 8 && surface.size() <= 16 &&
              surface.find('/') != std::string::npos &&
              surface.find('/', surface.find('/') + 1) !=
                  std::string::npos &&
              candidate.has_id()) {
            selected_id = candidate.id();
            selected_date = surface;
            found_date = true;
            break;
          }
        }
        ASSERT_TRUE(found_date)
            << "No real date candidate for きょう: "
            << command.output().DebugString();

        command.Clear();
        command.mutable_input()->set_type(commands::Input::SEND_COMMAND);
        command.mutable_input()->mutable_command()->set_type(
            commands::SessionCommand::SELECT_CANDIDATE);
        command.mutable_input()->mutable_command()->set_id(selected_id);
        ASSERT_TRUE(session.SendCommand(&command));
        ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
        ASSERT_TRUE(command.output().has_preedit());
        ASSERT_GE(command.output().preedit().segment_size(), 1);
        ASSERT_EQ(command.output().preedit().segment(0).value(),
                  selected_date) << command.output().DebugString();

        if (!automatic_commit) {
          command.Clear();
          ASSERT_TRUE(SendSpecialKey(commands::KeyEvent::ENTER, &session,
                                     &command));
          ASSERT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
        }

        // Enable live conversion for follow-on input, keeping date selection
        // deterministic across scenarios. No installed binary is touched.
        if (enable_followon_live_conversion) {
          config.set_use_live_conversion(true);
          session.SetConfig(config);
          session.SetKeyMapManager(
              std::make_shared<keymap::KeyMapManager>(config));
        }

        ASSERT_TRUE(SetSendKeyCommand("n", &command));
        if (next_context_mode == 1) {
          command.mutable_input()->mutable_context()->set_preceding_text(
              selected_date);
        } else if (next_context_mode == 2) {
          command.mutable_input()->mutable_context()->set_preceding_text(
              "前文。");
          command.mutable_input()->mutable_context()->set_zenz_preceding_text(
              "前文。");
          command.mutable_input()->mutable_context()->set_revision(42);
        }
        ASSERT_TRUE(session.SendKey(&command));
        const std::string first_key_result = command.output().has_result()
            ? command.output().result().value() : "<none>";
        const commands::Context& left = session.context().client_context();
        const std::string stored_left = left.has_preceding_text()
            ? left.preceding_text() : "<unset>";

        std::string live_surface;
        for (char key : std::string("itaiou")) {
          const std::string physical_key(1, key);
          ASSERT_TRUE(SendKey(physical_key, &session, &command));
        }
        if (command.output().has_preedit()) {
          for (const auto& segment : command.output().preedit().segment()) {
            live_surface += segment.value();
          }
        }
        const std::string live_kind = command.output().live_conversion()
            ? "yes" : "no";
        if (session.context().state() != ImeContext::CONVERSION) {
          command.Clear();
          ASSERT_TRUE(session.Convert(&command));
        }
        // Capture the final visible conversion, not merely the stored context.
        std::string final_surface;
        std::string first_segment;
        if (command.output().has_preedit()) {
          for (const auto& segment : command.output().preedit().segment()) {
            if (first_segment.empty()) {
              first_segment = segment.value();
            }
            final_surface += segment.value();
          }
        }
        // A key that accepts the selected candidate and starts the next
        // composition must refresh the left context just like a key typed
        // after an explicit Enter.  Both paths must preserve the committed
        // date as converter history and render a particle rather than digit.
        EXPECT_EQ(first_key_result,
                  automatic_commit ? selected_date : "<none>");
        EXPECT_EQ(stored_left,
                  next_context_mode == 1 ? selected_date : "<unset>");
        if (next_context_mode == 2) {
          EXPECT_FALSE(left.has_revision());
          // Zenz reads the text just committed too, not the stale snapshot.
          EXPECT_FALSE(left.has_zenz_preceding_text());
        }
        // Boundary tuning may group the leading particle with the next
        // content word.  Both splits preserve the selected date and
        // the correct converted surface checked below.
        EXPECT_TRUE(first_segment == "に" || first_segment == "に対応")
            << "Unexpected first segment: " << first_segment;
        EXPECT_EQ(final_surface, "に対応");
        if (enable_followon_live_conversion) {
          EXPECT_EQ(live_kind, "yes");
          EXPECT_EQ(live_surface, "に対応");
        } else {
          EXPECT_EQ(live_kind, "no");
          EXPECT_EQ(live_surface, "にたいおう");
        }
      }
    }
  }
  std::cout << "TITIQ_DATE_NEXT_KEY_REGRESSION=PASS scenarios=10" << std::endl;
}

// Typing/spelling corrections and Zenz live correction must work together.
namespace {
void ZenzReadingCorrectionSetupSession(
    Session* session, SessionTestPeer* peer,
    const std::shared_ptr<MockConverter>& converter,
    commands::Command* command) {
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_live_conversion_min_key_length(2);
  config.set_use_zenz_live_correction(true);
  config.set_zenz_live_correction_min_key_length(2);
  session->SetConfig(config);

  // "ふいんき" is shown as "雰囲気" with the reading "ふんいき".
  Segments segments;
  for (const auto& item : {std::pair<const char*, const char*>{"いい", "良い"},
                           {"ふいんき", "雰囲気"},
                           {"です", "です"}}) {
    Segment* segment = segments.add_segment();
    segment->set_key(item.first);
    converter::Candidate* candidate =
        AddCandidate(item.first, item.second, segment);
    if (std::string(item.first) == "ふいんき") {
      candidate->attributes |= converter::Attribute::SPELLING_CORRECTION;
      candidate->reading_correction =
          converter::Candidate::ReadingCorrection::kSpelling;
      candidate->corrected_reading = "ふんいき";
    }
  }
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly(DoAll(SetArgPointee<1>(segments), Return(true)));
  config.set_use_live_conversion(true);
  session->SetConfig(config);
  command->mutable_output()->Clear();
  ASSERT_TRUE(peer->MaybeStartLiveConversion(command));
  ASSERT_TRUE(command->output().zenz_live_correction_pending());
  ASSERT_TRUE(command->output().has_callback());
}
}  // namespace

TEST_F(SessionTest, ZenzSkipsUnalignedReadingCorrection) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer peer(session);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  InsertCharacterString("いいふいんきです", "abcdefgh", &session, &command);
  ZenzReadingCorrectionSetupSession(&session, &peer, converter, &command);
  // A corrected segment whose key no longer matches the live key.
  peer.live_conversion_preedit_output_().mutable_segment(1)->set_key("ふい");
  command.Clear();
  EXPECT_FALSE(peer.MaybeScheduleZenzLiveCorrection(&command));
}

// The user's word is protected from Zenz, not the whole segment it is in: in
// 戻り値の方 only 戻り値 is the user's, and 方 may still be fixed to 型.
TEST_F(SessionTest, ZenzCheckProtectsOnlyTheUsersWordInItsSegment) {
  auto engine = EngineFactory::Create().value();
  ASSERT_TRUE(engine);
  auto& dictionary = engine->GetModulesForTesting().GetUserDictionary();
  dictionary.WaitForReloader();
  user_dictionary::UserDictionaryStorage storage;
  auto* registered = storage.add_dictionaries();
  registered->set_id(1);
  registered->set_name("Zenz protection");
  auto* entry = registered->add_entries();
  entry->set_key("もどりち");
  entry->set_value("戻り値");
  entry->set_pos(user_dictionary::UserDictionary::NOUN);
  ASSERT_TRUE(dictionary.Load(storage));

  Session session(*engine);
  InitSessionToPrecomposition(&session);
  commands::Command command;
  const std::string reading = "もどりちのかた";
  InsertCharacterString(reading, std::string(reading.size(), 'a'), &session,
                        &command);
  const std::optional<engine::ConversionForCheck> check =
      session.context().converter().ConvertForCheck(
          session.context().composer(), session.context().client_context(),
          session.context().converter().conversion_preferences(), nullptr,
          nullptr);
  ASSERT_TRUE(check.has_value());
  ASSERT_TRUE(absl::StartsWith(check->value, "戻り値"));
  ASSERT_EQ(check->segments.size(), 1);
  ASSERT_EQ(check->user_ranges.size(), 1);
  EXPECT_EQ(check->user_ranges[0].first, 0);
  EXPECT_EQ(check->user_ranges[0].second, 3);
}

namespace {
// Mozc's text by reading, a word for each segment.
Segments WordsFor(absl::string_view key) {
  std::vector<std::pair<std::string, std::string>> words;
  if (key == "かいぎしつ") {
    words = {{"かいぎ", "会議"}, {"しつ", "室"}};
  } else if (key == "かいぎし") {
    words = {{"かいぎ", "会議"}, {"し", "氏"}};
  } else if (key == "かいぎしあ") {
    words = {{"かいぎ", "会議"}, {"しあ", "試合"}};
  } else if (key == "かいぎ") {
    words = {{"かいぎ", "会議"}};
  } else {
    return OneSegment(key, key);
  }
  Segments segments;
  for (const auto& [word_key, value] : words) {
    Segment* segment = segments.add_segment();
    segment->set_key(word_key);
    converter::Candidate* candidate = segment->add_candidate();
    candidate->key = candidate->content_key = word_key;
    candidate->value = candidate->content_value = value;
  }
  return segments;
}

std::string PreeditText(const commands::Command& command) {
  std::string text;
  for (const auto& segment : command.output().preedit().segment()) {
    text += segment.value();
  }
  return text;
}
}  // namespace

// While the reading is cut by Backspace, live conversion stops: the words
// shown whose reading is left stay, the rest of the reading is kana, and
// nothing is converted on screen or checked.  The next operation decides:
// cutting goes on, typing converts again, a commit commits what is shown,
// and the other keys act on the text Zenz checks then (Space, the arrows)
// or leave the conversion (Tab, Escape).  会議室 is typed and checked, then
// Backspace shows 会議し (Mozc would write 会議氏).
TEST_F(SessionTest, LiveDisplayHeldForDeletionByOperationTable) {
  enum class Op {
    kBackspace,
    kBackspaceWhileChecking,  // A letter, then Backspace while it is checked.
    kPunctuation,
    kPunctuationWhileChecking,
    kPunctuationAfterSwitch,
    kLetter,
    kSpace,
    kEnter,
    kTab,
    kLeft,
    kRight,
    kEscape,
    kSubmitCommand,
    kGetStatusCommand,
    kBackspaceAll,       // Backspace until nothing is left.
    kShiftLetter,        // Commits first, then types the letter.
    kModeKey,            // Eisu: the input mode by a key.
    kModeCommand,        // SWITCH_COMPOSITION_MODE.
    kCommitFirstSegment,  // Ctrl+Down.
    kImeOffKey,
    kPasswordThenEnter,  // The field turns a password's, then Enter.
    kStaleSelectCandidate,  // A list's candidate that is not there.
    kStaleSubmitCandidate,
    kCtrlDelete,  // No fix of Zenz's on screen: Mozc's Ctrl+Delete.
  };
  struct Want {
    std::string committed;
    std::string shown;          // The operation's own output.
    std::string shown_settled;  // After Zenz's check ends, if one runs.
    bool held = false;          // The display stays held for deletion.
    bool checking = false;      // A check runs after the operation.
  };
  struct Row {
    Op op;
    const char* name;
    Want want;
  };
  const Row kRows[] = {
      {Op::kBackspace, "backspace", {"", "会議", "会議", true}},
      {Op::kBackspaceWhileChecking,
       "backspace while checking",
       {"", "会議し", "会議し", true}},
      {Op::kPunctuation, "punctuation after deletion", {"会議し。", "", ""}},
      {Op::kPunctuationWhileChecking,
       "punctuation while checking",
       {"会議しあ。", "", ""}},
      {Op::kPunctuationAfterSwitch,
       "disable corrections before punctuation",
       {"会議し。", "", ""}},
      {Op::kLetter, "letter", {"", "会議しあ", "会議試合", false, true}},
      {Op::kSpace, "space", {"", "会議氏", "会議氏"}},
      {Op::kEnter, "enter", {"会議し", "", ""}},
      {Op::kTab, "tab", {"", "会議資料", "会議資料"}},
      {Op::kLeft, "left", {"", "会議氏", "会議氏"}},
      {Op::kRight, "right", {"", "会議氏", "会議氏"}},
      {Op::kEscape, "escape", {"", "かいぎし", "かいぎし"}},
      {Op::kSubmitCommand, "submit", {"会議し", "", ""}},
      // Gives no text: the screen keeps the display.
      {Op::kGetStatusCommand, "get status", {"", "", "", true}},
      {Op::kBackspaceAll, "backspace all", {"", "", ""}},
      {Op::kShiftLetter, "shift letter", {"会議し", "A", "A"}},
      // The mode key makes the checked text an ordinary conversion.
      {Op::kModeKey, "mode key", {"", "会議氏", "会議氏"}},
      // The mode command leaves the live text as it is shown.
      {Op::kModeCommand, "mode command", {"", "会議し", "会議し", true}},
      // Mozc's segments do not hold the display: all of it is committed.
      {Op::kCommitFirstSegment, "commit first segment", {"会議し", "", ""}},
      {Op::kImeOffKey, "ime off key", {"会議し", "", ""}},
      {Op::kPasswordThenEnter, "password then enter", {"会議し", "", ""}},
      {Op::kStaleSelectCandidate,
       "stale select candidate",
       {"", "会議し", "会議し", true}},
      {Op::kStaleSubmitCandidate,
       "stale submit candidate",
       {"", "会議し", "会議し", true}},
      // Mozc's text of the reading is shown, as for the arrows; nothing of
      // Zenz's is on screen to bring back or turn down.
      {Op::kCtrlDelete, "ctrl delete", {"", "会議氏", "会議氏"}},
  };
  for (const Row& row : kRows) {
    SCOPED_TRACE(row.name);
    MockEngine engine;
    std::shared_ptr<MockConverter> converter =
        CreateEngineConverterMock(&engine);
    Session session(engine);
    SessionTestPeer peer(session);
    InitSessionToPrecomposition(&session);

    config::Config config;
    config::ConfigHandler::GetDefaultConfig(&config);
    config.set_use_live_conversion(true);
    config.set_live_conversion_min_key_length(1);
    config.set_use_zenz_live_correction(true);
    config.set_zenz_live_correction_min_key_length(2);
    config.set_shift_key_mode_switch(config::Config::ASCII_INPUT_MODE);
    if (row.op == Op::kPunctuation || row.op == Op::kPunctuationWhileChecking ||
        row.op == Op::kPunctuationAfterSwitch) {
      config.set_use_auto_conversion(false);
      config.set_use_direct_commit(true);
      config.set_direct_commit_key(config::Config::DIRECT_COMMIT_KUTEN);
    }
    config.set_session_keymap(config::Config::CUSTOM);
    config.set_custom_keymap_table(
        "status\tkey\tcommand\n"
        "Precomposition\tOFF\tIMEOff\n"
        "Composition\tOFF\tIMEOff\n"
        "Conversion\tOFF\tIMEOff\n"
        "Conversion\tCtrl Down\tCommitOnlyFirstSegment\n"
        "Conversion\tEisu\tToggleAlphanumericMode\n"
        "Composition\tEnter\tCommit\n"
        "Composition\tSpace\tConvert\n"
        "Composition\tTab\tPredictAndConvert\n"
        "Composition\tBackspace\tBackspace\n"
        "Composition\tESC\tCancel\n"
        "Conversion\tEnter\tCommit\n"
        "Conversion\tSpace\tConvertNext\n"
        "Conversion\tTab\tPredictAndConvert\n"
        "Conversion\tLeft\tSegmentFocusLeft\n"
        "Conversion\tRight\tSegmentFocusRight\n"
        "Conversion\tBackspace\tCancel\n"
        "Conversion\tESC\tCancel\n"
        "Conversion\tCtrl Delete\tDeleteSelectedCandidate\n"
        "ZenzConversion\tCtrl Delete\tRevertZenzToMozc\n"
        "LiveConversion\tBackspace\tBackspace\n"
        "Prediction\tEnter\tCommit\n");
    session.SetConfig(config);
    session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config));

    EXPECT_CALL(*converter, StartConversion(_, _))
        .WillRepeatedly(
            [](const ConversionRequest& request, Segments* segments) {
              *segments = WordsFor(request.key());
              return true;
            });
    EXPECT_CALL(*converter, StartPrediction(_, _))
        .WillRepeatedly(
            [](const ConversionRequest& request, Segments* segments) {
              *segments = OneSegment(request.key(), "会議資料");
              return true;
            });
    auto calls = std::make_shared<std::atomic<int>>(0);
    peer.zenz_live_corrector_() = std::make_unique<ZenzLiveCorrector>(
        std::make_unique<ZenzVerifyAnswerClient>(calls));

    commands::Command command;
    // Runs Zenz's check to its end, as the client does by the callbacks.
    const auto settle = [&session](commands::Command* last) {
      for (int i = 0; i < 200 && last->output().has_callback(); ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(2));
        const commands::SessionCommand next =
            last->output().callback().session_command();
        commands::Command callback;
        SendZenzSessionCallback(&session, next, &callback);
        if (callback.output().has_preedit()) {
          *last = callback;
        } else {
          last->mutable_output()->clear_callback();
          if (callback.output().has_callback()) {
            *last->mutable_output()->mutable_callback() =
                callback.output().callback();
          }
        }
      }
    };

    InsertCharacterChars("kaigisitu", &session, &command);
    settle(&command);
    ASSERT_EQ(PreeditText(command), "会議室");
    ASSERT_FALSE(peer.pending_zenz_live_().pending);

    ASSERT_TRUE(SendKey("Backspace", &session, &command));
    // The words left stay; し is kana.  Mozc's text is neither shown nor
    // checked.
    EXPECT_EQ(PreeditText(command), "会議し");
    EXPECT_EQ(session.context().composer().GetQueryForConversion(),
              "かいぎし");
    EXPECT_FALSE(command.output().has_callback());
    EXPECT_FALSE(command.output().zenz_live_correction_pending());
    EXPECT_FALSE(peer.pending_zenz_live_().pending);
    ASSERT_TRUE(peer.held_live_conversion_display_().has_value());
    EXPECT_TRUE(peer.held_live_conversion_display_()->deleting);
    const int checks_before = calls->load();

    command.Clear();
    switch (row.op) {
      case Op::kBackspace:
        ASSERT_TRUE(SendKey("Backspace", &session, &command));
        break;
      case Op::kBackspaceWhileChecking:
        InsertCharacterChars("a", &session, &command);
        ASSERT_TRUE(peer.pending_zenz_live_().pending);
        EXPECT_EQ(PreeditText(command), "会議しあ");
        command.Clear();
        ASSERT_TRUE(SendKey("Backspace", &session, &command));
        break;
      case Op::kPunctuationWhileChecking:
        InsertCharacterChars("a", &session, &command);
        ASSERT_TRUE(peer.pending_zenz_live_().pending);
        ASSERT_EQ(PreeditText(command), "会議しあ");
        [[fallthrough]];
      case Op::kPunctuation:
      case Op::kPunctuationAfterSwitch:
        if (row.op == Op::kPunctuationAfterSwitch) {
          config.set_use_zenz_live_correction(false);
          session.SetConfig(config);
        }
        InsertCharacterString("。", ".", &session, &command);
        EXPECT_FALSE(peer.pending_direct_commit_learning_().pending);
        break;
      case Op::kLetter:
        InsertCharacterChars("a", &session, &command);
        break;
      case Op::kSpace:
        ASSERT_TRUE(SendKey("Space", &session, &command));
        break;
      case Op::kEnter:
        ASSERT_TRUE(SendKey("Enter", &session, &command));
        break;
      case Op::kTab:
        ASSERT_TRUE(SendKey("Tab", &session, &command));
        break;
      case Op::kLeft:
        ASSERT_TRUE(SendKey("Left", &session, &command));
        break;
      case Op::kRight:
        ASSERT_TRUE(SendKey("Right", &session, &command));
        break;
      case Op::kEscape:
        ASSERT_TRUE(SendKey("ESC", &session, &command));
        break;
      case Op::kSubmitCommand:
        SetSendCommandCommand(commands::SessionCommand::SUBMIT, &command);
        ASSERT_TRUE(session.SendCommand(&command));
        break;
      case Op::kGetStatusCommand:
        SetSendCommandCommand(commands::SessionCommand::GET_STATUS, &command);
        ASSERT_TRUE(session.SendCommand(&command));
        break;
      case Op::kBackspaceAll:
        for (int i = 0; i < 4; ++i) {
          command.Clear();
          ASSERT_TRUE(SendKey("Backspace", &session, &command));
        }
        EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
        break;
      case Op::kShiftLetter:
        ASSERT_TRUE(SendKey("A", &session, &command));
        break;
      case Op::kModeKey:
        ASSERT_TRUE(SendKey("Eisu", &session, &command));
        break;
      case Op::kModeCommand:
        SetSendCommandCommand(commands::SessionCommand::SWITCH_COMPOSITION_MODE,
                              &command);
        command.mutable_input()->mutable_command()->set_composition_mode(
            commands::HALF_ASCII);
        ASSERT_TRUE(session.SendCommand(&command));
        break;
      case Op::kCommitFirstSegment:
        ASSERT_TRUE(SendKey("Ctrl Down", &session, &command));
        break;
      case Op::kImeOffKey:
        ASSERT_TRUE(SendKey("OFF", &session, &command));
        break;
      case Op::kPasswordThenEnter:
        SetSendCommandCommand(commands::SessionCommand::SWITCH_INPUT_FIELD_TYPE,
                              &command);
        command.mutable_input()->mutable_context()->set_input_field_type(
            commands::Context::PASSWORD);
        ASSERT_TRUE(session.SendCommand(&command));
        EXPECT_TRUE(peer.held_live_conversion_display_().has_value());
        command.Clear();
        command.mutable_input()->mutable_context()->set_input_field_type(
            commands::Context::PASSWORD);
        ASSERT_TRUE(SendKey("Enter", &session, &command));
        break;
      case Op::kStaleSelectCandidate:
        SetSendCommandCommand(commands::SessionCommand::SELECT_CANDIDATE,
                              &command);
        command.mutable_input()->mutable_command()->set_id(999);
        session.SendCommand(&command);
        break;
      case Op::kStaleSubmitCandidate:
        SetSendCommandCommand(commands::SessionCommand::SUBMIT_CANDIDATE,
                              &command);
        command.mutable_input()->mutable_command()->set_id(999);
        session.SendCommand(&command);
        break;
      case Op::kCtrlDelete:
        ASSERT_TRUE(SendKey("Ctrl Delete", &session, &command));
        EXPECT_FALSE(peer.zenz_rejection_reverted_().has_value());
        break;
    }
    EXPECT_EQ(command.output().result().value(), row.want.committed);
    EXPECT_EQ(PreeditText(command), row.want.shown);
    EXPECT_EQ(peer.pending_zenz_live_().pending, row.want.checking);
    settle(&command);
    EXPECT_EQ(PreeditText(command), row.want.shown_settled);
    EXPECT_EQ(peer.held_live_conversion_display_().has_value() &&
                  peer.held_live_conversion_display_()->deleting,
              row.want.held);
    if (row.want.held) {
      // Nothing was checked while the reading was cut.
      EXPECT_EQ(calls->load(), checks_before);
    }
  }
}

// Live conversion off: Backspace edits the kana, as before.
TEST_F(SessionTest, BackspaceWithLiveConversionOffKeepsKana) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  SessionTestPeer peer(session);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(false);
  config.set_use_zenz_live_correction(true);
  session.SetConfig(config);
  EXPECT_CALL(*converter, StartConversion(_, _)).Times(0);

  commands::Command command;
  InsertCharacterChars("kaigisitu", &session, &command);
  ASSERT_TRUE(SendKey("Backspace", &session, &command));
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  EXPECT_EQ(PreeditText(command), "かいぎし");
  EXPECT_FALSE(command.output().live_conversion());
  EXPECT_FALSE(peer.held_live_conversion_display_().has_value());
  ASSERT_TRUE(SendKey("Enter", &session, &command));
  EXPECT_EQ(command.output().result().value(), "かいぎし");
}

// Without Zenz, the display held for deletion is the same.
TEST_F(SessionTest, LiveDisplayHeldForDeletionWithoutZenz) {
  MockEngine engine;
  std::shared_ptr<MockConverter> converter = CreateEngineConverterMock(&engine);
  Session session(engine);
  InitSessionToPrecomposition(&session);

  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);
  config.set_use_live_conversion(true);
  config.set_live_conversion_min_key_length(1);
  config.set_use_zenz_live_correction(false);
  session.SetConfig(config);
  EXPECT_CALL(*converter, StartConversion(_, _))
      .WillRepeatedly([](const ConversionRequest& request, Segments* segments) {
        *segments = WordsFor(request.key());
        return true;
      });

  commands::Command command;
  InsertCharacterChars("kaigisitu", &session, &command);
  ASSERT_EQ(PreeditText(command), "会議室");
  ASSERT_TRUE(SendKey("Backspace", &session, &command));
  EXPECT_EQ(PreeditText(command), "会議し");
  ASSERT_TRUE(SendKey("Enter", &session, &command));
  EXPECT_EQ(command.output().result().value(), "会議し");
}

}  // namespace session
}  // namespace mozc


namespace mozc::session {

// The history never joins the end of a sentence to what was typed after it,
// and conversion (Space) never offers what the history predicts.
class SentenceEndLearningTest : public TypingCorrectionRegressionTest {
 protected:
  void SetUp() override {
    TypingCorrectionRegressionTest::SetUp();
    config_.set_use_history_suggest(true);
    config_.set_use_dictionary_suggest(true);
  }

  void Commit(absl::string_view raw) {
    Session session(*engine_);
    Start(session, raw);
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    ASSERT_TRUE(SendKey("Enter", &session, &command_));
  }

  // The values offered after typing `raw` and pressing `key`.
  std::vector<std::string> Offered(absl::string_view raw,
                                   absl::string_view key) {
    Session session(*engine_);
    Start(session, raw);
    std::vector<std::string> values;
    if (key.empty()) {
      for (const auto& c : command_.output().candidate_window().candidate()) {
        values.push_back(c.value());
      }
      return values;
    }
    EXPECT_TRUE(SendKey(key, &session, &command_));
    values.push_back(GetComposition(command_));
    for (const auto& w : command_.output().all_candidate_words().candidates()) {
      values.push_back(w.value());
    }
    return values;
  }

  bool Learned(absl::string_view key, absl::string_view value) {
    return static_cast<bool>(
        engine_->GetModulesForTesting().GetUserHistoryStorage().Lookup(key,
                                                                      value));
  }
};

TEST_F(SentenceEndLearningTest, CommitPastSentenceEndIsLearnedPerSentence) {
  Commit("yoroshikuonegaishimasu.shi");
  ASSERT_EQ(command_.output().result().value(), "よろしくお願いします。し");
  EXPECT_FALSE(
      Learned("よろしくおねがいします。し", "よろしくお願いします。し"));
  EXPECT_TRUE(Learned("よろしくおねがいします", "よろしくお願いします"));
  // While typing, with Tab, and with Space: never the next sentence's start.
  for (const absl::string_view key : {"", "Tab", "Space"}) {
    SCOPED_TRACE(key);
    for (const std::string& value : Offered("yoro", key)) {
      EXPECT_FALSE(absl::StrContains(value, "。し")) << value;
    }
  }
}

// Live conversion on / off × the list shown while typing or not × the key.
// Space and Enter give the conversion of what was typed, never a sentence
// predicted from the input history.  (Space, ↓ and Tab by state: see
// SpaceDownTabByState; on the real input path, verify's
// picked_prediction_not_joined and history_prediction_down.)
TEST_F(SentenceEndLearningTest, SpaceAndEnterNeverGiveHistoryPrediction) {
  Commit("yoroshikuonegaishimasu");
  constexpr absl::string_view kPredicted = "よろしくお願いします";
  for (const bool live : {false, true}) {
    for (const bool list : {false, true}) {
      for (const absl::string_view key : {"Space", "Enter"}) {
        SCOPED_TRACE(absl::StrCat("live=", live, " list=", list, " key=", key));
        config_.set_use_live_conversion(live);
        config_.set_use_history_suggest(list);
        config_.set_use_dictionary_suggest(list);
        config_.set_use_realtime_conversion(list);
        Session session(*engine_);
        Start(session, "yoroshiku");
        EXPECT_EQ(command_.output().has_candidate_window(), list);
        ASSERT_TRUE(SendKey(key, &session, &command_));
        EXPECT_NE(key == "Enter" ? command_.output().result().value()
                                 : GetComposition(command_),
                  kPredicted);
        for (const auto& w :
             command_.output().all_candidate_words().candidates()) {
          EXPECT_NE(w.value(), kPredicted);
        }
      }
    }
  }
  config_.set_use_history_suggest(true);
  config_.set_use_dictionary_suggest(true);
}

// A prediction picked after typing part of its reading, then more typed: the
// reading stored is the prediction's own, never the part typed plus what was
// typed next (よろ+しく for よろしくお願いします+しく).
TEST_F(SentenceEndLearningTest, PickedPredictionKeepsItsOwnReading) {
  {
    Commit("yoroshikuonegaishimasu");
    {
      Session session(*engine_);
      Start(session, "yoro");
      ASSERT_TRUE(SendKey("Tab", &session, &command_));
      const int id = CandidateId("よろしくお願いします");
      ASSERT_GE(id, 0);
      SetSendCommandCommand(commands::SessionCommand::SELECT_CANDIDATE,
                            &command_);
      command_.mutable_input()->mutable_command()->set_id(id);
      ASSERT_TRUE(session.SendCommand(&command_));
      InsertCharacterChars("shiku", &session, &command_);
      ASSERT_TRUE(SendKey("Enter", &session, &command_));
    }
    engine_->GetModulesForTesting().GetUserHistoryStorage().ForEach(
        [](uint64_t, const prediction::UserHistoryStorage::Entry& e) {
          // Every kana of the value comes from the reading.
          size_t kana = 0;
          for (size_t i = 0; i < Util::CharsLen(e.value()); ++i) {
            if (Util::GetScriptType(Util::Utf8SubString(e.value(), i, 1)) ==
                Util::HIRAGANA) {
              ++kana;
            }
          }
          EXPECT_LE(kana, Util::CharsLen(e.key()))
              << e.key() << " -> " << e.value();
          return true;
        });
    for (const std::string& value : Offered("yoroshiku", "Tab")) {
      EXPECT_NE(value, "よろしくお願いしますしく");
    }
  }
}

// While typing with live conversion, Ctrl+Delete takes no word out of the
// candidates: the text shown was not chosen.
TEST_F(SentenceEndLearningTest, CtrlDeleteWhileTypingLiveKeepsTheWord) {
  config_.set_use_live_conversion(true);
  std::string top;
  {
    Session session(*engine_);
    Start(session, "kaigi");
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    top = GetComposition(command_);
  }
  {
    // Nothing changes: the text shown, the list, and what Esc does next.
    Session session(*engine_);
    Start(session, "kaigi");
    const commands::Output before = command_.output();
    const std::string typed = GetComposition(command_);
    ASSERT_TRUE(SendKey("Ctrl Delete", &session, &command_));
    EXPECT_EQ(GetComposition(command_), typed);
    EXPECT_EQ(command_.output().has_candidate_window(),
              before.has_candidate_window());
    if (before.has_candidate_window()) {
      EXPECT_EQ(command_.output().candidate_window().category(),
                before.candidate_window().category());
    }
    ASSERT_TRUE(SendKey("Escape", &session, &command_));
    commands::Command escaped = command_;
    Session other(*engine_);
    Start(other, "kaigi");
    ASSERT_TRUE(SendKey("Escape", &other, &command_));
    EXPECT_EQ(GetComposition(escaped), GetComposition(command_));
  }
  Session session(*engine_);
  Start(session, "kaigi");
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  EXPECT_EQ(GetComposition(command_), top);
  EXPECT_NE(CandidateId(top), -1);
}

// A prediction picked after typing part of its reading, then the rest of the
// reading typed by habit and committed: the two commits are not learned as
// one (おはよう+よう).  Nor is a word joined to itself typed again.
TEST_F(SentenceEndLearningTest, PickedPredictionIsNotJoinedToNextCommit) {
  {
    Session session(*engine_);
    Start(session, "ohayou");
    ASSERT_TRUE(SendKey("Enter", &session, &command_));
  }
  {
    Session session(*engine_);
    Start(session, "oha");
    ASSERT_TRUE(SendKey("Tab", &session, &command_));
    ASSERT_EQ(GetComposition(command_), "おはよう");
    InsertCharacterChars("you", &session, &command_);
    ASSERT_TRUE(SendKey("Enter", &session, &command_));
  }
  for (const absl::string_view key : {"", "Tab"}) {
    SCOPED_TRACE(key);
    for (const std::string& value : Offered("ohayou", key)) {
      EXPECT_NE(value, "おはようよう");
    }
  }
}

TEST_F(SentenceEndLearningTest, WordIsNotJoinedToItself) {
  Commit("kaigi");
  const std::string word = command_.output().result().value();
  Commit("kaigi");
  ASSERT_EQ(command_.output().result().value(), word);
  for (const std::string& value : Offered("kai", "")) {
    EXPECT_NE(value, word + word);
  }
}

// State × key: what Space, ↓ and Tab open, live conversion on and off, with
// the list shown while typing or not.
//
//   state                 key    opens
//   live text shown       Space  conversion candidates
//   live text shown       ↓      conversion candidates (as Space)
//   live text shown       Tab    predictions
//   typing, live off      Space  first conversion (list depends on setting)
//   typing, live off      ↓      predictions with the list shown, else none
//   typing, live off      Tab    predictions
//   prediction chosen     Space  the next prediction
//   prediction chosen     ↓      the next prediction
//   prediction chosen     Tab    the next prediction
TEST_F(SentenceEndLearningTest, SpaceDownTabByState) {
  Commit("yoroshikuonegaishimasu");
  const auto category = [&]() -> std::string {
    if (!command_.output().has_candidate_window()) return "none";
    return command_.output().candidate_window().category() ==
                   commands::PREDICTION
               ? "prediction"
               : command_.output().candidate_window().category() ==
                         commands::CONVERSION
                     ? "conversion"
                     : "suggestion";
  };
  for (const bool live : {false, true}) {
    for (const bool list : {false, true}) {
      config_.set_use_live_conversion(live);
      config_.set_use_history_suggest(list);
      config_.set_use_dictionary_suggest(list);
      config_.set_use_realtime_conversion(list);
      std::string space_shown;
      for (const absl::string_view key : {"Space", "Down", "Tab"}) {
        SCOPED_TRACE(absl::StrCat("typing live=", live, " list=", list,
                                  " key=", key));
        Session session(*engine_);
        Start(session, "yoroshiku");
        ASSERT_TRUE(SendKey(key, &session, &command_));
        const std::string opened = category();
        if (key == "Space") {
          space_shown = GetComposition(command_);
          EXPECT_NE(opened, "prediction");
        } else if (key == "Down") {
          if (live) {
            EXPECT_NE(opened, "prediction");
            EXPECT_EQ(GetComposition(command_), space_shown);
          } else {
            EXPECT_EQ(opened == "prediction", list);
          }
        } else {
          EXPECT_EQ(opened, "prediction");
        }
      }
      for (const absl::string_view key : {"Space", "Down", "Tab"}) {
        SCOPED_TRACE(absl::StrCat("prediction live=", live, " list=", list,
                                  " key=", key));
        Session session(*engine_);
        Start(session, "yoroshiku");
        ASSERT_TRUE(SendKey("Tab", &session, &command_));
        ASSERT_EQ(category(), "prediction");
        const auto& window = command_.output().candidate_window();
        ASSERT_TRUE(window.has_focused_index());
        const auto chosen = window.focused_index();
        ASSERT_GT(window.size(), chosen + 1);
        ASSERT_TRUE(SendKey(key, &session, &command_));
        // Space, ↓ and Tab alike: the next prediction.
        EXPECT_EQ(category(), "prediction");
        EXPECT_EQ(command_.output().candidate_window().focused_index(),
                  chosen + 1);
      }
    }
  }
  config_.set_use_history_suggest(true);
  config_.set_use_dictionary_suggest(true);
}

// A text learned before sentences were learned one at a time, going on past
// the end of one, is not offered.  The learned data is kept as it is.
TEST_F(SentenceEndLearningTest, BrokenLearnedTextIsNotOffered) {
  Commit("yoroshikuonegaishimasu");
  auto& storage = engine_->GetModulesForTesting().GetUserHistoryStorage();
  const auto learned =
      storage.Lookup("よろしくおねがいします", "よろしくお願いします");
  ASSERT_TRUE(learned);
  prediction::UserHistoryStorage::Entry broken = *learned;
  broken.set_key("よろしくおねがいします。しく");
  broken.set_value("よろしくお願いします。しく");
  storage.Insert(broken);
  ASSERT_TRUE(Learned("よろしくおねがいします。しく",
                      "よろしくお願いします。しく"));
  for (const absl::string_view key : {"", "Tab"}) {
    SCOPED_TRACE(key);
    for (const std::string& value : Offered("yoroshiku", key)) {
      EXPECT_FALSE(absl::StrContains(value, "。し")) << value;
    }
  }
  EXPECT_TRUE(Learned("よろしくおねがいします。しく",
                      "よろしくお願いします。しく"));
}

// A prediction picked, then another word: the two are learned together
// (おはよう, then 会議); only the rest of the reading typed on is not.
TEST_F(SentenceEndLearningTest, PickedPredictionThenAnotherWordIsJoined) {
  {
    Session session(*engine_);
    Start(session, "ohayou");
    ASSERT_TRUE(SendKey("Enter", &session, &command_));
  }
  {
    Session session(*engine_);
    Start(session, "oha");
    ASSERT_TRUE(SendKey("Tab", &session, &command_));
    ASSERT_EQ(GetComposition(command_), "おはよう");
    InsertCharacterChars("kaigi", &session, &command_);
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    ASSERT_TRUE(SendKey("Enter", &session, &command_));
    ASSERT_EQ(command_.output().result().value(), "会議");
  }
  const std::vector<std::string> offered = Offered("ohayou", "Tab");
  EXPECT_TRUE(absl::c_linear_search(offered, "おはよう会議"))
      << absl::StrJoin(offered, " ");
}

// A word picked as typed (かい → 回), the next typed on (ぎ): that is learned
// as typed.  But it does not grow by itself (ぎ回ぎ, 回ぎ回ぎ).
TEST_F(SentenceEndLearningTest, LearnedPhraseDoesNotGrowByItself) {
  config_.set_use_live_conversion(false);
  for (int round = 0; round < 3; ++round) {
    SCOPED_TRACE(round);
    Session session(*engine_);
    Start(session, "kai");
    ASSERT_TRUE(SendKey("Tab", &session, &command_));
    InsertCharacterChars("gi", &session, &command_);
    ASSERT_TRUE(SendKey("Enter", &session, &command_));
  }
  for (const absl::string_view key : {"", "Tab"}) {
    SCOPED_TRACE(key);
    const std::vector<std::string> offered = Offered("kai", key);
    for (const std::string& value : offered) {
      EXPECT_FALSE(absl::StrContains(value, "ぎ回") ||
                   absl::StrContains(value, "回ぎ回"))
          << absl::StrJoin(offered, " ");
    }
  }
}

// With live conversion and no list, Shift+Enter (bound to the list only)
// does nothing: after Backspace the text shown stays (りょ), and Enter
// commits what is shown.
TEST_F(SentenceEndLearningTest, UnboundKeyKeepsLiveDisplay) {
  config_.set_use_live_conversion(true);
  config_.set_use_history_suggest(false);
  config_.set_use_dictionary_suggest(false);
  config_.set_use_realtime_conversion(false);
  Session session(*engine_);
  Start(session, "ryou");
  ASSERT_TRUE(SendKey("Backspace", &session, &command_));
  const std::string shown = GetComposition(command_);
  ASSERT_TRUE(SendKey("Shift Enter", &session, &command_));
  const std::string after = GetComposition(command_);
  EXPECT_EQ(after, shown);
  ASSERT_TRUE(SendKey("Enter", &session, &command_));
  EXPECT_EQ(command_.output().result().value(), after);
  config_.set_use_history_suggest(true);
  config_.set_use_dictionary_suggest(true);
}

// With live conversion, the key that commits the first suggestion
// (Shift+Enter) commits the text shown, as Enter does.  Without live
// conversion it still commits the first suggestion.
TEST_F(SentenceEndLearningTest, ShiftEnterWithLiveCommitsTextShown) {
  {
    config_.set_use_live_conversion(true);
    Session session(*engine_);
    Start(session, "kaigi");
    ASSERT_TRUE(command_.output().has_candidate_window());
    const std::string shown = GetComposition(command_);
    ASSERT_TRUE(SendKey("Shift Enter", &session, &command_));
    EXPECT_EQ(command_.output().result().value(), shown);
  }
  {
    config_.set_use_live_conversion(false);
    Session session(*engine_);
    Start(session, "kaigi");
    ASSERT_TRUE(command_.output().has_candidate_window());
    ASSERT_GT(command_.output().candidate_window().candidate_size(), 0);
    const std::string first =
        command_.output().candidate_window().candidate(0).value();
    ASSERT_TRUE(SendKey("Shift Enter", &session, &command_));
    EXPECT_EQ(command_.output().result().value(), first);
  }
}

// Learned links that lead back to the same text (回 → ぎ → 回ぎ) are not
// joined into a text repeated (回ぎ回ぎ).
TEST_F(SentenceEndLearningTest, TextIsNotJoinedToItself) {
  Commit("kaigi");
  auto& storage = engine_->GetModulesForTesting().GetUserHistoryStorage();
  const std::string word = command_.output().result().value();
  const auto learned = storage.Lookup("かいぎ", word);
  ASSERT_TRUE(learned);
  using prediction::UserHistoryStorage;
  const auto make = [&](absl::string_view key, absl::string_view value,
                        absl::string_view next_key,
                        absl::string_view next_value) {
    UserHistoryStorage::Entry entry = *learned;
    entry.set_key(std::string(key));
    entry.set_value(std::string(value));
    entry.clear_next_entry_fps();
    if (!next_key.empty()) {
      entry.add_next_entry_fps(
          UserHistoryStorage::Fingerprint(next_key, next_value));
    }
    storage.Insert(entry);
  };
  make("かい", "回", "ぎ", "ぎ");
  make("ぎ", "ぎ", "かいぎ", "回ぎ");
  make("かいぎ", "回ぎ", "かいぎ", "回ぎ");
  for (const absl::string_view key : {"", "Tab"}) {
    SCOPED_TRACE(key);
    const std::vector<std::string> offered = Offered("kai", key);
    for (const std::string& value : offered) {
      EXPECT_FALSE(absl::StrContains(value, "回ぎ回ぎ"))
          << absl::StrJoin(offered, " ");
    }
  }
}

// A commit made by the loss of the focus (SUBMIT: a click elsewhere, a
// switch of apps) is not learned, live conversion on or off.  The text is
// still committed as shown.
TEST_F(SentenceEndLearningTest, CommitOnFocusLossIsNotLearned) {
  for (const bool live : {false, true}) {
    SCOPED_TRACE(live);
    engine_->GetModulesForTesting().GetUserHistoryStorage().Clear();
    config_.set_use_live_conversion(live);
    Session session(*engine_);
    Start(session, "kaigi");
    const std::string shown = GetComposition(command_);
    SetSendCommandCommand(commands::SessionCommand::SUBMIT, &command_);
    ASSERT_TRUE(session.SendCommand(&command_));
    EXPECT_EQ(command_.output().result().value(), shown);
    size_t entries = 0;
    engine_->GetModulesForTesting().GetUserHistoryStorage().ForEach(
        [&](uint64_t, const prediction::UserHistoryStorage::Entry&) {
          ++entries;
          return true;
        });
    EXPECT_EQ(entries, 0);
  }
}

// Commits other than by Enter are learned as Enter's are (live conversion on
// and off):
//   Shift+letter, live on   the text shown (Enter's)
//   "。" then Enter         the text before the punctuation, not with it
TEST_F(SentenceEndLearningTest, OtherCommitsAreLearnedAsEnters) {
  auto& storage = engine_->GetModulesForTesting().GetUserHistoryStorage();
  {
    SCOPED_TRACE("Shift+letter, live on");
    storage.Clear();
    config_.set_use_live_conversion(true);
    Session session(*engine_);
    Start(session, "kaigi");
    const std::string shown = GetComposition(command_);
    ASSERT_TRUE(SendKey("A", &session, &command_));
    ASSERT_EQ(command_.output().result().value(), shown);
    EXPECT_TRUE(Learned("かいぎ", shown));
  }
  for (const bool live : {false, true}) {
    SCOPED_TRACE(absl::StrCat("punctuation, live=", live));
    storage.Clear();
    config_.set_use_live_conversion(live);
    Session session(*engine_);
    Start(session, "kaigi.");
    ASSERT_TRUE(SendKey("Enter", &session, &command_));
    const std::string committed = command_.output().result().value();
    ASSERT_TRUE(absl::EndsWith(committed, "。")) << committed;
    const std::string word = committed.substr(0, committed.size() - 3);
    EXPECT_TRUE(Learned("かいぎ", word)) << word;
    EXPECT_FALSE(Learned("かいぎ。", committed));
  }
}

// The Mac commits with no context on a click elsewhere, on a switch of apps
// (SUBMIT) and on a click on a candidate (SUBMIT_CANDIDATE).  Text typed in a
// password field is learned by neither.
TEST_F(SentenceEndLearningTest, PasswordFieldCommitWithoutContextLearnsNothing) {
  commands::Context password;
  password.set_input_field_type(commands::Context::PASSWORD);
  for (const auto type : {commands::SessionCommand::SUBMIT,
                          commands::SessionCommand::SUBMIT_CANDIDATE}) {
    SCOPED_TRACE(type);
    engine_->GetModulesForTesting().GetUserHistoryStorage().Clear();
    Session session(*engine_);
    session.SetConfig(config_);
    InitSessionToPrecomposition(&session);
    InsertCharacterCharsWithContext("kanji", password, &session, &command_);
    for (int i = 0; i < 2; ++i) {
      ASSERT_TRUE(SetSendKeyCommand("Space", &command_));
      *command_.mutable_input()->mutable_context() = password;
      ASSERT_TRUE(session.SendKey(&command_));
    }
    int id = 0;
    if (command_.output().has_candidate_window() &&
        command_.output().candidate_window().candidate_size() > 1) {
      id = command_.output().candidate_window().candidate(1).id();
    }
    SetSendCommandCommand(type, &command_);
    command_.mutable_input()->clear_context();
    if (type == commands::SessionCommand::SUBMIT_CANDIDATE) {
      command_.mutable_input()->mutable_command()->set_id(id);
    }
    ASSERT_TRUE(session.SendCommand(&command_));
    ASSERT_TRUE(command_.output().has_result());
    size_t entries = 0;
    engine_->GetModulesForTesting().GetUserHistoryStorage().ForEach(
        [&](uint64_t, const prediction::UserHistoryStorage::Entry&) {
          ++entries;
          return true;
        });
    EXPECT_EQ(entries, 0);
  }
}

// A password field (macOS secure input) learns nothing: neither the input
// history nor the order of conversion candidates.
TEST_F(SentenceEndLearningTest, PasswordFieldLearnsNothing) {
  commands::Context password;
  password.set_input_field_type(commands::Context::PASSWORD);
  auto send = [&](Session& session, absl::string_view key) {
    ASSERT_TRUE(SetSendKeyCommand(key, &command_));
    *command_.mutable_input()->mutable_context() = password;
    ASSERT_TRUE(session.SendKey(&command_));
  };
  // The first and second conversion candidates of かんじ as normally typed.
  std::string first, second;
  {
    Session session(*engine_);
    Start(session, "kanji");
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    first = GetComposition(command_);
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    second = GetComposition(command_);
    ASSERT_NE(first, second);
  }
  {
    Session session(*engine_);
    session.SetConfig(config_);
    InitSessionToPrecomposition(&session);
    InsertCharacterCharsWithContext("kanji", password, &session, &command_);
    send(session, "Space");
    send(session, "Space");
    send(session, "Enter");
  }
  size_t entries = 0;
  engine_->GetModulesForTesting().GetUserHistoryStorage().ForEach(
      [&](uint64_t, const prediction::UserHistoryStorage::Entry&) {
        ++entries;
        return true;
      });
  EXPECT_EQ(entries, 0);
  Session session(*engine_);
  Start(session, "kanji");
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  EXPECT_EQ(GetComposition(command_), first);
}

// The reading's kana on the first page of Space's list, the character-kind
// keys while typing, and Space on a chosen prediction.  macOS keymap, Zenz
// off, live conversion on and off.
class KanaAndCharacterKindTest : public TypingCorrectionRegressionTest {
 protected:
  void SetUp() override {
    TypingCorrectionRegressionTest::SetUp();
    config_.set_session_keymap(config::Config::MACOS);
    config_.set_use_zenz_live_correction(false);
    config_.set_use_history_suggest(true);
    config_.set_use_dictionary_suggest(true);
  }

  std::vector<std::string> Page() const {
    std::vector<std::string> values;
    for (const auto& c : command_.output().candidate_window().candidate()) {
      values.push_back(c.value());
    }
    return values;
  }

  int Focused() const {
    if (!command_.output().has_candidate_window() ||
        !command_.output().candidate_window().has_focused_index()) {
      return -1;
    }
    return command_.output().candidate_window().focused_index();
  }
};

// State × key (Space's list; the predictions of Tab are not changed):
//   reading         list longer than a page   first page
//   たましん         yes                       タマシン stays 5th, たましん 9th
//   とうきょう       yes                       トウキョウ stays 3rd, とうきょう 9th
// Each the same with live conversion on (the first Space opens the list) and
// off (the first Space converts; the list is the same).
TEST_F(KanaAndCharacterKindTest, SpaceListHasReadingKanaOnFirstPage) {
  for (const bool live : {false, true}) {
    SCOPED_TRACE(absl::StrCat("live=", live));
    config_.set_use_live_conversion(live);
    {
      Session session(*engine_);
      Start(session, "tamasinn");
      ASSERT_TRUE(SendKey("Space", &session, &command_));
      if (!live) {
        // The list opens with the next Space, on the second candidate.
        ASSERT_TRUE(SendKey("Space", &session, &command_));
      }
      EXPECT_THAT(Page(),
                  ElementsAre("他マシン", "多マシン", "他麻疹", "他麻しん",
                              "タマシン", "多麻疹", "多麻しん", "玉神",
                              "たましん"));
    }
    {
      Session session(*engine_);
      Start(session, "toukyou");
      ASSERT_TRUE(SendKey("Space", &session, &command_));
      if (!live) {
        ASSERT_TRUE(SendKey("Space", &session, &command_));
      }
      const std::vector<std::string> page = Page();
      ASSERT_EQ(page.size(), 9);
      EXPECT_EQ(page[2], "トウキョウ");
      EXPECT_EQ(page[8], "とうきょう");
    }
  }
}

// Shift+← → resizes a segment: its new list follows the same rule.
TEST_F(KanaAndCharacterKindTest, ResizedSegmentKeepsReadingKanaOnFirstPage) {
  config_.set_use_live_conversion(false);
  Session session(*engine_);
  Start(session, "kyouhatamasinn");
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  ASSERT_TRUE(SendKey("Right", &session, &command_));
  ASSERT_TRUE(SendKey("Shift Left", &session, &command_));
  ASSERT_TRUE(SendKey("Shift Right", &session, &command_));
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  const std::vector<std::string> page = Page();
  ASSERT_EQ(page.size(), 9);
  EXPECT_THAT(page, Contains("たましん"));
  EXPECT_THAT(page, Contains("タマシン"));
}

// State × key (the keys that change the kind of characters):
//   state                       key            works on              then
//   live text shown             Ctrl+J, F6     the last segment      Enter commits all
//   live text shown             Ctrl+K, F7     the last segment
//   live text shown             Esc after it   -                     the reading
//   before live starts or off   Ctrl+K, F7     the whole reading
//   after Space (a segment)     F6             the segment chosen
TEST_F(KanaAndCharacterKindTest, CharacterKindKeysWhileTypingLive) {
  config_.set_use_live_conversion(true);
  // F6 first: the commit with Ctrl+J below teaches たましん, which then
  // shows while typing.
  for (const absl::string_view key : {"F6", "Ctrl j"}) {
    SCOPED_TRACE(key);
    Session session(*engine_);
    Start(session, "kyouhatamasinn");
    ASSERT_EQ(GetComposition(command_), "今日は他マシン");
    ASSERT_TRUE(SendKey(key, &session, &command_));
    EXPECT_EQ(GetComposition(command_), "今日はたましん");
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
    // No list opens, nothing is committed.
    EXPECT_EQ(Focused(), -1);
    EXPECT_FALSE(command_.output().has_result());
    if (key == "Ctrl j") {
      ASSERT_TRUE(SendKey("Enter", &session, &command_));
      EXPECT_EQ(command_.output().result().value(), "今日はたましん");
    }
  }
  for (const absl::string_view key : {"Ctrl k", "F7"}) {
    SCOPED_TRACE(key);
    Session session(*engine_);
    Start(session, "kyouhatamasinn");
    ASSERT_TRUE(SendKey(key, &session, &command_));
    EXPECT_EQ(GetComposition(command_), "今日はタマシン");
  }
  {
    // Esc after it: the whole text goes back to the reading.
    Session session(*engine_);
    Start(session, "kyouhatamasinn");
    ASSERT_TRUE(SendKey("Ctrl j", &session, &command_));
    ASSERT_TRUE(SendKey("Escape", &session, &command_));
    EXPECT_EQ(GetComposition(command_), "きょうはたましん");
    EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
  }
  {
    // One segment: the whole text.
    Session session(*engine_);
    Start(session, "tamasinn");
    ASSERT_TRUE(SendKey("Ctrl j", &session, &command_));
    EXPECT_EQ(GetComposition(command_), "たましん");
  }
}

TEST_F(KanaAndCharacterKindTest, CharacterKindKeysWhileTypingWithoutLive) {
  config_.set_use_live_conversion(false);
  Session session(*engine_);
  Start(session, "kyouhatamasinn");
  ASSERT_TRUE(SendKey("Ctrl k", &session, &command_));
  EXPECT_EQ(GetComposition(command_), "キョウハタマシン");
}

TEST_F(KanaAndCharacterKindTest, CharacterKindKeysAfterSpaceOnChosenSegment) {
  for (const bool live : {false, true}) {
    SCOPED_TRACE(absl::StrCat("live=", live));
    config_.set_use_live_conversion(live);
    Session session(*engine_);
    Start(session, "kyouhatamasinn");
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    ASSERT_EQ(GetComposition(command_), "今日は他マシン");
    // The first segment is chosen.
    ASSERT_TRUE(SendKey("F6", &session, &command_));
    EXPECT_EQ(GetComposition(command_), "きょうは他マシン");
  }
}

// State × key (a prediction chosen with Tab):
//   key           gives
//   Space         the next prediction, as ↓ and Tab
//   Esc           what was typed, pending roman letters included
//   Esc, Enter    commits what was typed
//   Enter         commits the prediction
// Live conversion on and off.
TEST_F(KanaAndCharacterKindTest, SpaceOnChosenPrediction) {
  for (const bool live : {false, true}) {
    SCOPED_TRACE(absl::StrCat("live=", live));
    config_.set_use_live_conversion(live);
    {
      Session session(*engine_);
      Start(session, "tamas");
      const std::string typed = GetComposition(command_);
      ASSERT_TRUE(SendKey("Tab", &session, &command_));
      const int first = Focused();
      ASSERT_TRUE(SendKey("Space", &session, &command_));
      ASSERT_EQ(command_.output().candidate_window().category(),
                commands::PREDICTION);
      EXPECT_EQ(Focused(), first + 1);
      ASSERT_TRUE(SendKey("Escape", &session, &command_));
      EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
      EXPECT_EQ(GetComposition(command_), typed);
      ASSERT_TRUE(SendKey("Enter", &session, &command_));
      EXPECT_EQ(command_.output().result().value(), typed);
    }
    {
      Session session(*engine_);
      Start(session, "tamas");
      ASSERT_TRUE(SendKey("Tab", &session, &command_));
      ASSERT_TRUE(SendKey("Space", &session, &command_));
      const std::string shown = GetComposition(command_);
      ASSERT_TRUE(SendKey("Enter", &session, &command_));
      EXPECT_EQ(command_.output().result().value(), shown);
    }
  }
}

// Space after Esc is unchanged: the whole sentence back to its reading.
// Without live conversion, Esc while typing clears it all.
TEST_F(KanaAndCharacterKindTest, EscapeUnchanged) {
  for (const bool live : {false, true}) {
    SCOPED_TRACE(absl::StrCat("live=", live));
    config_.set_use_live_conversion(live);
    Session session(*engine_);
    Start(session, "kyouhatamasinn");
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    ASSERT_TRUE(SendKey("Escape", &session, &command_));
    EXPECT_EQ(GetComposition(command_), "きょうはたましん");
  }
  config_.set_use_live_conversion(false);
  Session session(*engine_);
  Start(session, "kyouhatamasinn");
  ASSERT_TRUE(SendKey("Escape", &session, &command_));
  EXPECT_EQ(GetComposition(command_), "");
}

// The Kana key pressed twice while composing (TOGGLE_HIRAGANA_KATAKANA):
// Ctrl+J (DisplayAsHiragana) or Ctrl+K (DisplayAsFullKatakana) on the same
// target, whatever the keys are bound to.  The target in hiragana turns to
// katakana; any other (kanji, katakana, letters) to hiragana.
//   state                       target               1st        2nd        3rd
//   live text shown             the last segment     たましん   タマシン   たましん
//   before live starts or off   the whole reading    katakana   hiragana   katakana
//   after Space (a segment)     the segment chosen   きょうは   キョウハ   きょうは
//   typing, Shift letters mixed as Ctrl+K, then as Ctrl+J
//   nothing typed               no toggle (macOS requests reconversion or undo)
// Nothing is committed and no list opens; Enter commits what is shown, Esc
// is as after Ctrl+J/K.
class KanaDoubleTapTest : public KanaAndCharacterKindTest {
 protected:
  bool Toggle(Session& session) {
    command_.Clear();
    command_.mutable_input()->set_type(commands::Input::SEND_COMMAND);
    command_.mutable_input()->mutable_command()->set_type(
        commands::SessionCommand::TOGGLE_HIRAGANA_KATAKANA);
    return session.SendCommand(&command_);
  }
};

TEST_F(KanaDoubleTapTest, TypingWithLiveConversionTurnsTheLastSegment) {
  config_.set_use_live_conversion(true);
  Session session(*engine_);
  Start(session, "kyouhatamasinn");
  ASSERT_EQ(GetComposition(command_), "今日は他マシン");
  for (const absl::string_view want :
       {"今日はたましん", "今日はタマシン", "今日はたましん", "今日はタマシン"}) {
    SCOPED_TRACE(want);
    ASSERT_TRUE(Toggle(session));
    EXPECT_TRUE(command_.output().consumed());
    EXPECT_EQ(GetComposition(command_), want);
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
    EXPECT_EQ(Focused(), -1);
    EXPECT_FALSE(command_.output().has_result());
  }
  ASSERT_TRUE(SendKey("Enter", &session, &command_));
  EXPECT_EQ(command_.output().result().value(), "今日はタマシン");
}

TEST_F(KanaDoubleTapTest, TypingWithLiveConversionThenEscape) {
  config_.set_use_live_conversion(true);
  Session session(*engine_);
  Start(session, "kyouhatamasinn");
  ASSERT_TRUE(Toggle(session));
  ASSERT_TRUE(SendKey("Escape", &session, &command_));
  EXPECT_EQ(GetComposition(command_), "きょうはたましん");
  EXPECT_EQ(session.context().state(), ImeContext::COMPOSITION);
}

TEST_F(KanaDoubleTapTest, TypingWithoutLiveConversionTurnsTheWholeReading) {
  config_.set_use_live_conversion(false);
  Session session(*engine_);
  Start(session, "kyouhatamasinn");
  ASSERT_EQ(GetComposition(command_), "きょうはたましん");
  for (const absl::string_view want :
       {"キョウハタマシン", "きょうはたましん", "キョウハタマシン"}) {
    SCOPED_TRACE(want);
    ASSERT_TRUE(Toggle(session));
    EXPECT_TRUE(command_.output().consumed());
    EXPECT_EQ(GetComposition(command_), want);
    EXPECT_FALSE(command_.output().has_result());
  }
  ASSERT_TRUE(SendKey("Enter", &session, &command_));
  EXPECT_EQ(command_.output().result().value(), "キョウハタマシン");
}

TEST_F(KanaDoubleTapTest, AfterSpaceTurnsTheSegmentChosen) {
  for (const bool live : {false, true}) {
    SCOPED_TRACE(absl::StrCat("live=", live));
    config_.set_use_live_conversion(live);
    Session session(*engine_);
    Start(session, "kyouhatamasinn");
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    ASSERT_EQ(GetComposition(command_), "今日は他マシン");
    for (const absl::string_view want :
         {"きょうは他マシン", "キョウハ他マシン", "きょうは他マシン"}) {
      SCOPED_TRACE(want);
      ASSERT_TRUE(Toggle(session));
      EXPECT_EQ(GetComposition(command_), want);
      EXPECT_FALSE(command_.output().has_result());
    }
    // The next segment, as Ctrl+J/K would.
    ASSERT_TRUE(SendKey("Right", &session, &command_));
    ASSERT_TRUE(Toggle(session));
    EXPECT_EQ(GetComposition(command_), "きょうはたましん");
  }
}

// Each press gives what Ctrl+K, then Ctrl+J, gives on the same text: with
// letters typed with Shift in the kana mode too.
TEST_F(KanaDoubleTapTest, SameAsCtrlKThenCtrlJ) {
  struct Case {
    bool live;
    absl::string_view typed;
    absl::string_view key;  // The key that gives the same.
  };
  for (const Case& c : std::vector<Case>{
           {false, "kyouhatamasinn", "Ctrl k"},
           {false, "aiAbc", "Ctrl k"},
           {false, "tamaSinn", "Ctrl k"},
           {true, "kyouhatamasinn", "Ctrl j"},
           {true, "aiAbc", "Ctrl j"},
           {true, "tamaSinn", "Ctrl j"},
       }) {
    SCOPED_TRACE(absl::StrCat("live=", c.live, " typed=", c.typed));
    config_.set_use_live_conversion(c.live);
    Session by_keys(*engine_);
    Start(by_keys, c.typed);
    const std::string typed_shown = GetComposition(command_);
    ASSERT_TRUE(SendKey(c.key, &by_keys, &command_));
    const std::string first = GetComposition(command_);
    Session by_kana(*engine_);
    Start(by_kana, c.typed);
    ASSERT_TRUE(Toggle(by_kana));
    EXPECT_EQ(GetComposition(command_), first) << "shown: " << typed_shown;
  }
  // Shift letters, live conversion off: katakana, then hiragana.
  config_.set_use_live_conversion(false);
  Session by_keys(*engine_);
  Start(by_keys, "aiAbc");
  ASSERT_TRUE(SendKey("Ctrl k", &by_keys, &command_));
  ASSERT_TRUE(SendKey("Ctrl j", &by_keys, &command_));
  const std::string second = GetComposition(command_);
  Session by_kana(*engine_);
  Start(by_kana, "aiAbc");
  ASSERT_TRUE(Toggle(by_kana));
  ASSERT_TRUE(Toggle(by_kana));
  EXPECT_EQ(GetComposition(command_), second);
}

TEST_F(KanaDoubleTapTest, NothingTyped) {
  Session session(*engine_);
  session.SetConfig(config_);
  InitSessionToPrecomposition(&session);
  ASSERT_TRUE(Toggle(session));
  EXPECT_FALSE(command_.output().has_preedit());
  EXPECT_FALSE(command_.output().has_result());
  EXPECT_EQ(session.context().state(), ImeContext::PRECOMPOSITION);
}


// State × key: Space and ↓ move forward, Shift+Space and ↑ move backward.
// The first such key on live text opens the list on the text shown. In a
// conversion, moving between segments hides the list but keeps its order
// and each segment's choice. Enter commits the text shown.
//
//   #  state                                       first key       then
//   1  live text shown                             page 1, shown   moves
//   2  live on or off, ← → Home End, including     moves from the choice
//      a return to a segment                       in the original order
//      Shift+← → or the first segment committed   moves           moves
//   3  Zenz's fix, or its check under way          page 1, shown   moves
//      (ZenzLiveSpaceOrDownKeepsTheFixShown,
//      ZenzCheckStateByOperationTable)
//   4  a prediction chosen by Tab, then Space      next prediction
//   5  live text or conversion, F6 to F10,         first (↓) or    moves
//      Ctrl+J/K or the Kana key twice              last (↑)
//   6  live off, typing, Ctrl+K/F7, then Space     as row 8
//   7  live on, before conversion or after Esc,    page 1, the 1st moves
//      then Space
//   8  live off, typing, Space                     1st, list per   2nd
//                                                  setting
//   9  a candidate clicked                         from it
//   10 reconversion                                the list is open: moves
class FirstConvertKeyTest : public KanaDoubleTapTest {
 protected:
  // The focused entry of the list shown, in the list of the other kinds
  // when it is there.
  std::string FocusedValue() const {
    if (!command_.output().has_candidate_window()) {
      return "";
    }
    const commands::CandidateWindow& window =
        command_.output().candidate_window();
    if (window.has_sub_candidate_window() &&
        window.sub_candidate_window().has_focused_index()) {
      const commands::CandidateWindow& sub = window.sub_candidate_window();
      for (const auto& c : sub.candidate()) {
        if (c.index() == sub.focused_index()) return c.value();
      }
      return "";
    }
    if (!window.has_focused_index()) {
      return "";
    }
    for (const auto& c : window.candidate()) {
      if (c.index() == window.focused_index()) return c.value();
    }
    return "";
  }

  // The text of the segment chosen, or the whole text with no segment
  // chosen.
  std::string Highlighted() const {
    std::string all;
    for (const auto& segment : command_.output().preedit().segment()) {
      if (segment.annotation() == commands::Preedit::Segment::HIGHLIGHT) {
        return segment.value();
      }
      all += segment.value();
    }
    return all;
  }

  static bool IsNext(absl::string_view key) {
    return key == "Space" || key == "Down";
  }

  // The first key: the list opens with `shown` chosen, the text unchanged.
  void ExpectOpensOnShown(Session& session, absl::string_view key,
                          const std::string& shown) {
    ASSERT_TRUE(SendKey(key, &session, &command_));
    EXPECT_TRUE(command_.output().consumed());
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
    EXPECT_FALSE(command_.output().live_conversion());
    EXPECT_EQ(GetComposition(command_), shown);
    ASSERT_TRUE(command_.output().has_candidate_window());
    const commands::CandidateWindow& window =
        command_.output().candidate_window();
    EXPECT_EQ(window.category(), commands::CONVERSION);
    ASSERT_GT(window.candidate_size(), 0);
    EXPECT_EQ(window.candidate(0).index(), 0) << "not the first page";
    EXPECT_EQ(FocusedValue(), Highlighted());
  }

  // A key after a conversion goes on in the list at once: the next or the
  // previous candidate, with the list open.
  void ExpectGoesOn(Session& session, absl::string_view key,
                    const std::string& shown) {
    ASSERT_TRUE(SendKey(key, &session, &command_));
    EXPECT_TRUE(command_.output().consumed());
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
    ASSERT_TRUE(command_.output().has_candidate_window());
    EXPECT_EQ(FocusedValue(), Highlighted());
    EXPECT_NE(GetComposition(command_), shown);
  }

  // The same key again goes down or up the list.
  void ExpectMoves(Session& session, absl::string_view key) {
    const int before = Focused();
    ASSERT_GE(before, 0);
    ASSERT_TRUE(SendKey(key, &session, &command_));
    if (IsNext(key)) {
      EXPECT_EQ(Focused(), before + 1);
    } else {
      EXPECT_NE(Focused(), before);
      EXPECT_GE(Focused(), 0);
    }
  }

  void UseKeymap(Session& session, config::Config::SessionKeymap keymap) {
    config_.set_session_keymap(keymap);
    session.SetConfig(config_);
    session.SetKeyMapManager(std::make_shared<keymap::KeyMapManager>(config_));
  }

  // Both Mac keymaps bind ↓ to the next candidate during conversion.
  void Start(Session& session, absl::string_view raw) {
    UseKeymap(session, keymap_);
    InitSessionToPrecomposition(&session);
    InsertCharacterChars(raw, &session, &command_);
  }

  static constexpr absl::string_view kKeys[] = {"Space", "Down", "Shift Space",
                                                "Up"};
  static constexpr config::Config::SessionKeymap kKeymaps[] = {
      config::Config::MACOS, config::Config::KOTOERI};
  config::Config::SessionKeymap keymap_ = config::Config::MACOS;
};

// The reading is marked only while the minimum length alone delays live
// conversion. Editing in the middle never starts it, even at the minimum.
TEST_F(FirstConvertKeyTest, CrossingLiveMinimumWhileEditing) {
  enum Display { kPlain, kReading, kLive };
  struct Step {
    absl::string_view key;
    absl::string_view reading;
    size_t cursor;
    Display display;
  };
  const Step steps[] = {
      {"a", "あ", 1, kReading},
      {"i", "あい", 2, kReading},
      {"u", "あいう", 3, kLive},
      {"e", "あいうえ", 4, kLive},
      {"Backspace", "あいう", 3, kLive},
      {"Backspace", "あい", 2, kReading},
      {"Left", "あい", 1, kPlain},
      {"u", "あうい", 2, kPlain},
      {"Delete", "あう", 2, kReading},
      {"i", "あうい", 3, kLive},
  };
  config_.set_live_conversion_min_key_length(3);
  for (const bool live : {false, true}) {
    config_.set_use_live_conversion(live);
    Session session(*engine_);
    Start(session, "");
    for (const Step& step : steps) {
      SCOPED_TRACE(absl::StrCat("live=", live, " key=", step.key,
                                " reading=", step.reading));
      ASSERT_TRUE(SendKey(step.key, &session, &command_));
      const auto& composer = session.context().composer();
      EXPECT_EQ(composer.GetQueryForConversion(), step.reading);
      EXPECT_EQ(composer.GetCursor(), step.cursor);
      EXPECT_FALSE(command_.output().has_result());
      EXPECT_EQ(command_.output().pre_live_conversion_reading(),
                live && step.display == kReading);
      EXPECT_EQ(command_.output().live_conversion(),
                live && step.display == kLive);
      if (!live || step.display != kLive) {
        EXPECT_EQ(GetComposition(command_), step.reading);
      }
    }
  }
}

TEST_F(FirstConvertKeyTest, LiveMinimumExcludesAsciiAndPasswordFields) {
  config_.set_use_live_conversion(true);
  config_.set_live_conversion_min_key_length(2);
  for (const auto mode :
       {commands::HALF_ASCII, commands::FULL_ASCII, commands::HIRAGANA}) {
    SCOPED_TRACE(mode);
    Session session(*engine_);
    Start(session, "");
    if (mode == commands::HIRAGANA) {
      SwitchInputFieldType(commands::Context::PASSWORD, &session);
    } else {
      SwitchCompositionMode(mode, &session);
    }
    for (const auto key : {"a", "i"}) {
      ASSERT_TRUE(SendKey(key, &session, &command_));
      ASSERT_TRUE(command_.output().has_preedit());
      EXPECT_FALSE(command_.output().pre_live_conversion_reading());
      EXPECT_FALSE(command_.output().live_conversion());
    }
  }
}

TEST_F(FirstConvertKeyTest, LiveMinimumIgnoresTrailingSymbols) {
  config_.set_use_live_conversion(true);
  config_.set_live_conversion_min_key_length(2);
  // へ alone is below the minimum. A string of symbols has no reading
  // that could be converted even if the minimum were one.
  for (const auto& [raw, shown, reading] :
       {std::tuple{"he-", "へー", true}, std::tuple{"--", "ーー", false}}) {
    SCOPED_TRACE(raw);
    Session session(*engine_);
    Start(session, raw);
    EXPECT_EQ(GetComposition(command_), shown);
    EXPECT_FALSE(command_.output().live_conversion());
    EXPECT_EQ(command_.output().pre_live_conversion_reading(), reading);
  }
}

// Rows 1 and 8.
TEST_F(FirstConvertKeyTest, Typing) {
  for (const config::Config::SessionKeymap keymap : kKeymaps) {
  keymap_ = keymap;
  for (const absl::string_view raw : {"kaigi", "kyouhaiitenki"}) {
    for (const bool list : {false, true}) {
      config_.set_use_history_suggest(list);
      config_.set_use_dictionary_suggest(list);
      config_.set_use_realtime_conversion(list);
      config_.set_use_live_conversion(true);
      for (const absl::string_view key : kKeys) {
        SCOPED_TRACE(absl::StrCat("1 raw=", raw, " list=", list, " key=", key));
        Session session(*engine_);
        Start(session, raw);
        ASSERT_TRUE(command_.output().live_conversion());
        const std::string shown = GetComposition(command_);
        ExpectOpensOnShown(session, key, shown);
        EXPECT_EQ(Focused(), 0);
        ExpectMoves(session, key);
        EXPECT_NE(GetComposition(command_), shown);
      }
      config_.set_use_live_conversion(false);
      {
        SCOPED_TRACE(absl::StrCat("8 raw=", raw, " list=", list));
        Session session(*engine_);
        Start(session, raw);
        ASSERT_TRUE(SendKey("Space", &session, &command_));
        EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
        EXPECT_LE(Focused(), 0);
        const std::string converted = GetComposition(command_);
        ASSERT_TRUE(SendKey("Space", &session, &command_));
        EXPECT_EQ(Focused(), 1);
        EXPECT_NE(GetComposition(command_), converted);
      }
    }
  }
  }
}

// State × key: after opening the list or choosing another conversion of
// きょうは, typing the first い already distinguishes the two modes.
//   live   Space    first i                   second i       Enter
//   on     once     keep 今日は uncommitted   keep typing    commit all
//   on     twice    keep きょうは uncommitted keep typing    commit all
//   off    either   commit the chosen word    compose いい   commit いい
TEST_F(FirstConvertKeyTest, TypingAfterConversionByState) {
  // Each row starts with the same candidates, independent of earlier commits.
  config_.set_history_learning_level(config::Config::READ_ONLY);
  for (const auto keymap : kKeymaps) {
    keymap_ = keymap;
    for (const bool live : {true, false}) {
      config_.set_use_live_conversion(live);
      for (const int spaces : {1, 2}) {
        SCOPED_TRACE(absl::StrCat("keymap=", keymap, " live=", live,
                                  " spaces=", spaces));
        Session session(*engine_);
        Start(session, "kyouha");
        for (int i = 0; i < spaces; ++i) {
          ASSERT_TRUE(SendKey("Space", &session, &command_));
          ASSERT_FALSE(command_.output().has_result());
        }
        const std::string chosen = spaces == 1 ? "今日は" : "きょうは";
        ASSERT_EQ(GetComposition(command_), chosen);

        ASSERT_TRUE(SendKey("i", &session, &command_));
        if (live) {
          EXPECT_FALSE(command_.output().has_result());
          EXPECT_TRUE(absl::StartsWith(GetComposition(command_), chosen));
        } else {
          EXPECT_EQ(command_.output().result().value(), chosen);
          EXPECT_EQ(GetComposition(command_), "い");
        }
        EXPECT_EQ(session.context().composer().GetQueryForConversion(),
                  live ? "きょうはい" : "い");

        ASSERT_TRUE(SendKey("i", &session, &command_));
        EXPECT_FALSE(command_.output().has_result());
        EXPECT_EQ(session.context().composer().GetQueryForConversion(),
                  live ? "きょうはいい" : "いい");
        const std::string shown = GetComposition(command_);
        if (live) {
          EXPECT_TRUE(absl::StartsWith(shown, chosen));
          EXPECT_GT(shown.size(), chosen.size());
        } else {
          EXPECT_EQ(shown, "いい");
        }
        ASSERT_TRUE(SendKey("Enter", &session, &command_));
        EXPECT_EQ(command_.output().result().value(), shown);
        EXPECT_FALSE(command_.output().has_preedit());
      }
    }
  }
}

// After typing on, the original choice can still be edited as a segment.
TEST_F(FirstConvertKeyTest, EarlierChoiceRemainsEditableAfterTyping) {
  config_.set_use_live_conversion(true);
  Session session(*engine_);
  Start(session, "kyouha");
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  ASSERT_EQ(GetComposition(command_), "きょうは");
  InsertCharacterChars("ii", &session, &command_);
  const std::string shown = GetComposition(command_);
  ASSERT_TRUE(absl::StartsWith(shown, "きょうは"));
  const std::string suffix = shown.substr(std::string("きょうは").size());
  ASSERT_FALSE(suffix.empty());

  ASSERT_TRUE(SendKey("End", &session, &command_));
  EXPECT_EQ(Highlighted(), suffix);
  ASSERT_TRUE(SendKey("Left", &session, &command_));
  EXPECT_EQ(Highlighted(), "きょうは");
  ASSERT_TRUE(SendKey("F7", &session, &command_));
  EXPECT_FALSE(command_.output().has_result());
  EXPECT_EQ(GetComposition(command_), "キョウハ" + suffix);
  ASSERT_TRUE(SendKey("Enter", &session, &command_));
  EXPECT_EQ(command_.output().result().value(), "キョウハ" + suffix);
}

// An explicit conversion ends a syllable. A live preview alone still lets
// the next vowel or y combine with the unfinished n.
TEST_F(FirstConvertKeyTest, TrailingNWhenTypingAfterConversion) {
  config_.set_use_live_conversion(true);
  struct Case {
    absl::string_view raw;
    int spaces;
    absl::string_view tail;
    absl::string_view reading;
  };
  const Case cases[] = {
      {"nihon", 0, "a", "にほな"},   {"nihon", 0, "ya", "にほにゃ"},
      {"nihon", 1, "no", "にほんの"}, {"nihon", 2, "no", "にほんの"},
      {"nihon", 2, "ya", "にほんや"}, {"nihon", 2, "a", "にほんあ"},
      {"n", 0, "a", "な"},           {"n", 1, "a", "んあ"},
  };
  for (const Case& c : cases) {
    SCOPED_TRACE(absl::StrCat(c.raw, " spaces=", c.spaces, " + ", c.tail));
    Session session(*engine_);
    Start(session, c.raw);
    for (int i = 0; i < c.spaces; ++i) {
      ASSERT_TRUE(SendKey("Space", &session, &command_));
    }
    for (const char key : c.tail) {
      ASSERT_TRUE(SendKey(std::string(1, key), &session, &command_));
      EXPECT_FALSE(command_.output().has_result());
      if (c.spaces == 2) {
        EXPECT_TRUE(absl::StartsWith(GetComposition(command_), "にほん"));
      }
    }
    EXPECT_EQ(session.context().composer().GetQueryForConversion(), c.reading);
    EXPECT_EQ(session.context().composer().GetRawString(),
              absl::StrCat(c.raw, c.tail));
  }
}

TEST_F(FirstConvertKeyTest, FullCompositionKeepsNextKeystroke) {
  config_.set_use_live_conversion(true);
  Session session(*engine_);
  Start(session, "kyouha");
  SessionTestPeer(session).context_()->mutable_composer()->set_max_length(4);
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  ASSERT_EQ(GetComposition(command_), "きょうは");
  ASSERT_TRUE(SendKey("i", &session, &command_));
  EXPECT_EQ(command_.output().result().value(), "きょうは");
  EXPECT_EQ(GetComposition(command_), "い");
}

// Adding は normally joins 今日 and は. A chosen きょう stays its own
// segment, even below the length at which live conversion normally starts.
TEST_F(FirstConvertKeyTest, KeepChoiceAcrossNewSegmentBoundary) {
  config_.set_use_live_conversion(true);
  for (const int minimum : {2, 20}) {
    SCOPED_TRACE(minimum);
    config_.set_live_conversion_min_key_length(minimum);
    Session session(*engine_);
    Start(session, "kyou");
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    ASSERT_EQ(GetComposition(command_), "きょう");
    for (const auto tail : {"ha", "ii"}) {
      InsertCharacterChars(tail, &session, &command_);
      EXPECT_FALSE(command_.output().has_result());
      ASSERT_GE(command_.output().preedit().segment_size(), 2);
      EXPECT_EQ(command_.output().preedit().segment(0).value(), "きょう");
    }
    EXPECT_EQ(session.context().composer().GetQueryForConversion(),
              "きょうはいい");
  }
}

TEST_F(FirstConvertKeyTest, KeepBothChoicesWhileTyping) {
  config_.set_use_live_conversion(true);
  Session session(*engine_);
  Start(session, "kyouhaiitenki");
  for (const auto key : {"Space", "Space", "Right", "Space"}) {
    ASSERT_TRUE(SendKey(key, &session, &command_));
  }
  ASSERT_EQ(GetComposition(command_), "きょうは良い天気");
  for (const auto key : {"d", "e", "s", "u"}) {
    ASSERT_TRUE(SendKey(key, &session, &command_));
    EXPECT_FALSE(command_.output().has_result());
  }
  EXPECT_TRUE(absl::StartsWith(GetComposition(command_), "きょうは良い"));
  EXPECT_EQ(session.context().composer().GetQueryForConversion(),
            "きょうはいいてんきです");
}

// Resizing fixes the reading span, not the spelling. The rest of the text
// can still be segmented and converted as more letters arrive.
TEST_F(FirstConvertKeyTest, KeepResizedSegmentWhenTyping) {
  config_.set_use_live_conversion(true);
  struct Case {
    std::vector<absl::string_view> keys;
    absl::string_view resized;
    int index;
  };
  const Case cases[] = {
      {{"Shift Left"}, "きょう", 0},
      {{"Shift Right"}, "きょうはい", 0},
      {{"Shift Right", "Shift Right", "Shift Left"}, "きょうはい", 0},
      {{"Space", "Right", "Shift Left"}, "いいてん", 1},
  };
  for (const Case& c : cases) {
    SCOPED_TRACE(absl::StrJoin(c.keys, ", "));
    Session session(*engine_);
    Start(session, "kyouhaiitenki");
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    for (const auto key : c.keys) {
      ASSERT_TRUE(SendKey(key, &session, &command_));
    }
    const auto check = [&] {
      const auto& preedit = command_.output().preedit();
      ASSERT_GT(preedit.segment_size(), c.index + 1);
      EXPECT_EQ(preedit.segment(c.index).key(), c.resized);
      if (c.index == 1) {
        EXPECT_EQ(preedit.segment(0).key(), "きょうは");
        EXPECT_EQ(preedit.segment(0).value(), "きょうは");
      }
    };
    check();
    for (const auto key : {"d", "e", "s", "u"}) {
      SCOPED_TRACE(key);
      ASSERT_TRUE(SendKey(key, &session, &command_));
      EXPECT_FALSE(command_.output().has_result());
      check();
    }
    EXPECT_EQ(session.context().composer().GetQueryForConversion(),
              "きょうはいいてんきです");
  }
}

TEST_F(FirstConvertKeyTest, LiveMinimumDoesNotDelayResumingEditedSegments) {
  config_.set_use_live_conversion(true);
  config_.set_live_conversion_min_key_length(20);
  Session session(*engine_);
  Start(session, "kyouhaiitenki");
  ASSERT_TRUE(command_.output().pre_live_conversion_reading());
  ASSERT_FALSE(command_.output().live_conversion());
  for (const auto key : {"Space", "Space", "Right", "Shift Left", "Space"}) {
    ASSERT_TRUE(SendKey(key, &session, &command_));
  }
  const auto check_choices = [&] {
    EXPECT_FALSE(command_.output().has_result());
    const auto& preedit = command_.output().preedit();
    ASSERT_GE(preedit.segment_size(), 3);
    EXPECT_EQ(preedit.segment(0).key(), "きょうは");
    EXPECT_EQ(preedit.segment(0).value(), "きょうは");
    EXPECT_EQ(preedit.segment(1).key(), "いいてん");
    EXPECT_EQ(preedit.segment(1).value(), "いい点");
  };
  check_choices();
  for (const auto key : {"d", "e", "s", "u", "Backspace", "s", "u"}) {
    SCOPED_TRACE(key);
    ASSERT_TRUE(SendKey(key, &session, &command_));
    EXPECT_TRUE(command_.output().live_conversion());
    EXPECT_FALSE(command_.output().pre_live_conversion_reading());
    check_choices();
  }
  EXPECT_EQ(session.context().composer().GetQueryForConversion(),
            "きょうはいいてんきです");
}

TEST_F(FirstConvertKeyTest, ResizeAgainAndChooseAfterTyping) {
  config_.set_use_live_conversion(true);
  Session session(*engine_);
  Start(session, "kyouhaiitenki");
  for (const auto key : {"Space", "Shift Right", "d", "e"}) {
    ASSERT_TRUE(SendKey(key, &session, &command_));
    ASSERT_FALSE(command_.output().has_result());
  }
  ASSERT_GT(command_.output().preedit().segment_size(), 1);
  ASSERT_EQ(command_.output().preedit().segment(0).key(), "きょうはい");
  // Shorten the same segment and select a spelling for its new reading.
  for (const auto key : {"Space", "Shift Left", "Shift Left", "Space"}) {
    ASSERT_TRUE(SendKey(key, &session, &command_));
  }
  const std::string chosen = FocusedValue();
  ASSERT_FALSE(chosen.empty());
  InsertCharacterChars("su", &session, &command_);
  ASSERT_GT(command_.output().preedit().segment_size(), 1);
  EXPECT_EQ(command_.output().preedit().segment(0).key(), "きょう");
  EXPECT_EQ(command_.output().preedit().segment(0).value(), chosen);
  EXPECT_EQ(session.context().composer().GetQueryForConversion(),
            "きょうはいいてんきです");
}

TEST_F(FirstConvertKeyTest, EditingInsideResizedSegmentReleasesBoundary) {
  config_.set_use_live_conversion(true);
  Session session(*engine_);
  Start(session, "kyouha");
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  ASSERT_TRUE(SendKey("Shift Left", &session, &command_));
  ASSERT_EQ(command_.output().preedit().segment_size(), 2);
  ASSERT_EQ(command_.output().preedit().segment(0).key(), "きょう");
  // Deleting only は leaves the resized segment intact.
  ASSERT_TRUE(SendKey("Backspace", &session, &command_));
  InsertCharacterChars("ha", &session, &command_);
  ASSERT_EQ(command_.output().preedit().segment_size(), 2);
  ASSERT_EQ(command_.output().preedit().segment(0).key(), "きょう");
  // Delete into きょう, then retype the same reading.
  ASSERT_TRUE(SendKey("Backspace", &session, &command_));
  ASSERT_TRUE(SendKey("Backspace", &session, &command_));
  ASSERT_EQ(session.context().composer().GetQueryForConversion(), "きょ");
  InsertCharacterChars("uha", &session, &command_);
  ASSERT_EQ(command_.output().preedit().segment_size(), 1);
  EXPECT_EQ(command_.output().preedit().segment(0).key(), "きょうは");
}

TEST_F(FirstConvertKeyTest, TypingAfterResizeWithoutLiveCommitsConversion) {
  config_.set_use_live_conversion(false);
  Session session(*engine_);
  Start(session, "kyouhaiitenki");
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  ASSERT_TRUE(SendKey("Shift Left", &session, &command_));
  ASSERT_GT(command_.output().preedit().segment_size(), 1);
  ASSERT_EQ(command_.output().preedit().segment(0).key(), "きょう");
  const std::string shown = GetComposition(command_);
  ASSERT_TRUE(SendKey("d", &session, &command_));
  EXPECT_EQ(command_.output().result().value(), shown);
  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "d");
}

TEST_F(FirstConvertKeyTest, EditingChosenReadingDropsChoice) {
  config_.set_use_live_conversion(true);
  Session session(*engine_);
  Start(session, "kyouha");
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  ASSERT_EQ(GetComposition(command_), "きょうは");
  for (const auto key : {"i", "Backspace", "Backspace"}) {
    ASSERT_TRUE(SendKey(key, &session, &command_));
    EXPECT_FALSE(command_.output().has_result());
  }
  ASSERT_EQ(session.context().composer().GetQueryForConversion(), "きょう");
  InsertCharacterChars("ha", &session, &command_);
  EXPECT_EQ(GetComposition(command_), "今日は");
}

TEST_F(FirstConvertKeyTest, KeepChoiceWhenTypingAfterUndo) {
  config_.set_use_live_conversion(true);
  const auto& history = engine_->GetModulesForTesting().GetUserHistoryStorage();
  const auto frequency = [&](absl::string_view key, absl::string_view value) {
    const auto entry = history.Lookup(key, value);
    return entry ? entry->suggestion_freq() : 0;
  };
  Session session(*engine_);
  Start(session, "kyouha");
  commands::Capability capability;
  capability.set_text_deletion(commands::Capability::DELETE_PRECEDING_TEXT);
  session.set_client_capability(capability);
  for (const auto key : {"Space", "Space", "Enter"}) {
    ASSERT_TRUE(SendKey(key, &session, &command_));
  }
  ASSERT_EQ(command_.output().result().value(), "きょうは");
  ASSERT_EQ(frequency("きょうは", "きょうは"), 1);
  command_.Clear();
  ASSERT_TRUE(session.Undo(&command_));
  EXPECT_EQ(command_.output().deletion_range().length(), 4);
  EXPECT_EQ(frequency("きょうは", "きょうは"), 0);
  ASSERT_EQ(GetComposition(command_), "きょうは");
  ASSERT_TRUE(SendKey("i", &session, &command_));
  EXPECT_FALSE(command_.output().has_result());
  EXPECT_TRUE(absl::StartsWith(GetComposition(command_), "きょうは"));
  EXPECT_EQ(session.context().composer().GetQueryForConversion(), "きょうはい");

  // Type on, change only the first word, and learn the new text once.
  ASSERT_TRUE(SendKey("i", &session, &command_));
  ASSERT_FALSE(command_.output().has_result());
  const std::string shown = GetComposition(command_);
  ASSERT_TRUE(absl::StartsWith(shown, "きょうは"));
  const std::string suffix = shown.substr(std::string("きょうは").size());
  ASSERT_FALSE(suffix.empty());
  for (const auto key : {"End", "Left", "Space"}) {
    ASSERT_TRUE(SendKey(key, &session, &command_));
    EXPECT_FALSE(command_.output().has_result());
  }
  const std::string chosen = FocusedValue();
  ASSERT_FALSE(chosen.empty());
  EXPECT_NE(chosen, "きょうは");
  EXPECT_EQ(GetComposition(command_), chosen + suffix);
  ASSERT_TRUE(SendKey("Enter", &session, &command_));
  EXPECT_EQ(command_.output().result().value(), chosen + suffix);
  EXPECT_FALSE(command_.output().has_preedit());
  EXPECT_EQ(frequency("きょうは", "きょうは"), 0);
  EXPECT_EQ(frequency("きょうはいい", chosen + suffix), 1);
}

// Row 2: a segment moved to, resized, or left by the first segment's
// commit is converted already: the key goes on in its list at once.
TEST_F(FirstConvertKeyTest, SegmentMovedResizedOrLeft) {
  struct Move {
    config::Config::SessionKeymap keymap;
    absl::string_view key;
  };
  const Move kMoves[] = {
      {config::Config::MACOS, "Right"},
      {config::Config::MACOS, "Left"},
      {config::Config::MACOS, "Home"},
      {config::Config::MACOS, "End"},
      {config::Config::MACOS, "Shift Right"},
      {config::Config::MACOS, "Shift Left"},
      // Kotoeri's, the default on the Mac.
      {config::Config::KOTOERI, "Right"},
      {config::Config::KOTOERI, "Left"},
      {config::Config::KOTOERI, "Home"},
      {config::Config::KOTOERI, "End"},
      {config::Config::KOTOERI, "Shift Right"},
      {config::Config::KOTOERI, "Shift Left"},
      // The first segment committed: Ctrl+↓ on MS-IME's keymap.
      {config::Config::MSIME, "Ctrl Down"},
  };
  for (const bool live : {true, false}) {
    // Live conversion off, the list opened by a second Space first, or
    // not; on, Space opened it, or not.
    for (const bool list_before : {false, true}) {
      for (const Move& move : kMoves) {
        for (const absl::string_view key : kKeys) {
          // ↓ is no candidate key on MS-IME's keymap.
          if (move.keymap == config::Config::MSIME && key == "Down") {
            continue;
          }
          SCOPED_TRACE(absl::StrCat("2 live=", live, " list=", list_before,
                                    " move=", move.key, " key=", key));
          config_.set_use_live_conversion(live);
          Session session(*engine_);
          UseKeymap(session, move.keymap);
          InitSessionToPrecomposition(&session);
          InsertCharacterChars("toukyoutofutyuusikoremasa", &session,
                               &command_);
          if (!live) {
            ASSERT_TRUE(SendKey("Space", &session, &command_));
          }
          if (list_before) {
            ASSERT_TRUE(SendKey("Space", &session, &command_));
            ASSERT_GE(Focused(), 0);
          }
          ASSERT_TRUE(SendKey(move.key, &session, &command_));
          ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
          ASSERT_EQ(Focused(), -1);
          const std::string shown = GetComposition(command_);
          ExpectGoesOn(session, key, shown);
          if (IsNext(key)) {
            EXPECT_GE(Focused(), 1);
          }
        }
      }
    }
  }
  config_.set_session_keymap(config::Config::MACOS);
}

// Row 2: the same key must reach the same neighbor with or without → ←.
TEST_F(FirstConvertKeyTest, ReturningToSegmentKeepsCandidateOrder) {
  for (const auto keymap : kKeymaps) {
    keymap_ = keymap;
    for (const bool live : {false, true}) {
      config_.set_use_live_conversion(live);
      for (const int index : {1, 2}) {
        for (const auto key : kKeys) {
          SCOPED_TRACE(absl::StrCat("keymap=", keymap, " live=", live,
                                    " index=", index, " key=", key));
          Session direct(*engine_);
          Session returned(*engine_);
          for (Session* session : {&direct, &returned}) {
            Start(*session, "kyouhaiitenki");
            for (int i = 0; i <= index; ++i) {
              ASSERT_TRUE(SendKey("Space", session, &command_));
            }
            ASSERT_EQ(Focused(), index);
          }
          const auto page = Page();
          const std::string chosen = FocusedValue();
          const std::string shown = GetComposition(command_);
          ASSERT_TRUE(SendKey("Right", &returned, &command_));
          EXPECT_EQ(GetComposition(command_), shown);
          EXPECT_EQ(Highlighted(), "いい天気");
          ASSERT_TRUE(SendKey("Left", &returned, &command_));
          EXPECT_EQ(GetComposition(command_), shown);
          EXPECT_EQ(Highlighted(), chosen);
          EXPECT_EQ(Focused(), -1);

          const int neighbor = index + (IsNext(key) ? 1 : -1);
          ExpectGoesOn(direct, key, shown);
          EXPECT_EQ(Focused(), neighbor);
          EXPECT_EQ(Page(), page);
          const std::string expected = GetComposition(command_);
          ExpectGoesOn(returned, key, shown);
          EXPECT_EQ(Focused(), neighbor);
          EXPECT_EQ(Page(), page);
          EXPECT_EQ(GetComposition(command_), expected);
        }
      }
    }
  }
}

TEST_F(FirstConvertKeyTest, EnterAfterReturningCommitsBothChoices) {
  config_.set_history_learning_level(config::Config::READ_ONLY);
  for (const bool live : {false, true}) {
    config_.set_use_live_conversion(live);
    for (const bool change_second : {false, true}) {
      SCOPED_TRACE(absl::StrCat("live=", live,
                                " change_second=", change_second));
      Session session(*engine_);
      Start(session, "kyouhaiitenki");
      for (const auto key : {"Space", "Space", "Right"}) {
        ASSERT_TRUE(SendKey(key, &session, &command_));
      }
      ASSERT_EQ(GetComposition(command_), "きょうはいい天気");
      if (change_second) {
        ASSERT_TRUE(SendKey("Space", &session, &command_));
        ASSERT_EQ(GetComposition(command_), "きょうは良い天気");
        const auto page = Page();
        for (const auto key : {"Left", "Right", "Home", "End"}) {
          ASSERT_TRUE(SendKey(key, &session, &command_));
          EXPECT_EQ(GetComposition(command_), "きょうは良い天気");
        }
        ASSERT_TRUE(SendKey("Up", &session, &command_));
        EXPECT_EQ(Page(), page);
        EXPECT_EQ(GetComposition(command_), "きょうはいい天気");
        ASSERT_TRUE(SendKey("Down", &session, &command_));
      }
      const std::string chosen =
          change_second ? "きょうは良い天気" : "きょうはいい天気";
      ASSERT_TRUE(SendKey("Left", &session, &command_));
      EXPECT_EQ(Highlighted(), "きょうは");
      EXPECT_EQ(GetComposition(command_), chosen);
      EXPECT_FALSE(command_.output().has_result());
      ASSERT_TRUE(SendKey("Enter", &session, &command_));
      EXPECT_EQ(command_.output().result().value(), chosen);
      EXPECT_FALSE(command_.output().has_preedit());
    }
  }
}

// In an open conversion list, Tab advances just like Space. A number
// selects the corresponding row without committing or extending the text.
TEST_F(FirstConvertKeyTest, TabAndNumberInConversionList) {
  config_.set_selection_shortcut(config::Config::SHORTCUT_123456789);
  for (const auto keymap : kKeymaps) {
    keymap_ = keymap;
    for (const bool live : {false, true}) {
      SCOPED_TRACE(absl::StrCat("keymap=", keymap, " live=", live));
      config_.set_use_live_conversion(live);
      Session session(*engine_);
      Start(session, "kyouha");
      ASSERT_TRUE(SendKey("Space", &session, &command_));
      ASSERT_TRUE(SendKey("Space", &session, &command_));
      ASSERT_EQ(Focused(), 1);
      const auto page = Page();
      ASSERT_GE(page.size(), 3);
      for (const auto& [key, row] :
           {std::pair{"Tab", 2}, std::pair{"2", 1}, std::pair{"Space", 2}}) {
        SCOPED_TRACE(key);
        ASSERT_TRUE(SendKey(key, &session, &command_));
        EXPECT_FALSE(command_.output().has_result());
        EXPECT_EQ(command_.output().candidate_window().category(),
                  commands::CONVERSION);
        EXPECT_EQ(Page(), page);
        EXPECT_EQ(Focused(), row);
        EXPECT_EQ(GetComposition(command_), page[row]);
      }
    }
  }
}

// With live conversion, → and ← leave the prediction for the first and last
// segments of the typed reading. Without it, they only close the list.
TEST_F(FirstConvertKeyTest, ArrowsOnChosenPrediction) {
  config_.set_use_realtime_conversion(true);
  for (const auto keymap : kKeymaps) {
    keymap_ = keymap;
    for (const bool live : {false, true}) {
      config_.set_use_live_conversion(live);
      for (const absl::string_view key : {"Right", "Left"}) {
        SCOPED_TRACE(absl::StrCat("keymap=", keymap, " live=", live,
                                  " key=", key));
        Session session(*engine_);
        Start(session, "kyouhaiitenki");
        ASSERT_TRUE(SendKey("Tab", &session, &command_));
        ASSERT_EQ(command_.output().candidate_window().category(),
                  commands::PREDICTION);
        const std::string prediction = GetComposition(command_);
        ASSERT_TRUE(SendKey(key, &session, &command_));
        EXPECT_FALSE(command_.output().has_result());
        EXPECT_EQ(session.context().composer().GetQueryForConversion(),
                  "きょうはいいてんき");
        if (live) {
          EXPECT_EQ(GetComposition(command_), "今日はいい天気");
          EXPECT_EQ(Highlighted(), key == "Right" ? "今日は" : "いい天気");
          EXPECT_EQ(FocusedValue(), Highlighted());
          EXPECT_EQ(command_.output().candidate_window().category(),
                    commands::CONVERSION);
        } else {
          EXPECT_EQ(GetComposition(command_), prediction);
          EXPECT_FALSE(command_.output().has_candidate_window());
          EXPECT_EQ(command_.output().all_candidate_words().category(),
                    commands::PREDICTION);
        }
      }
    }
  }
}

// Row 4: Space on a prediction chosen goes to the next prediction, as ↓.
TEST_F(FirstConvertKeyTest, ChosenPredictionThenSpace) {
  for (const bool live : {false, true}) {
    SCOPED_TRACE(absl::StrCat("4 live=", live));
    config_.set_use_live_conversion(live);
    Session session(*engine_);
    Start(session, "yoroshiku");
    ASSERT_TRUE(SendKey("Tab", &session, &command_));
    ASSERT_EQ(command_.output().candidate_window().category(),
              commands::PREDICTION);
    const int first = Focused();
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    ASSERT_TRUE(command_.output().has_candidate_window());
    EXPECT_EQ(command_.output().candidate_window().category(),
              commands::PREDICTION);
    EXPECT_EQ(Focused(), first + 1);
  }
}

// Rows 5 and 6: the kind of characters changed only shows the text in that
// kind.  Without live conversion, typing, Space converts the reading as
// anywhere.  On a conversion, Space and ↓ go to the next candidate: from the
// other kinds, the last entry of the list, that is the first, the
// conversion's own.
TEST_F(FirstConvertKeyTest, KindOfCharactersChanged) {
  const absl::string_view kSwitches[] = {"kana", "kana2", "Ctrl j", "Ctrl k",
                                         "F6",   "F7",    "F8",     "F9",
                                         "F10"};
  for (const config::Config::SessionKeymap keymap : kKeymaps) {
  keymap_ = keymap;
  for (const bool live : {false, true}) {
    for (const bool after_space : {false, true}) {
      for (const absl::string_view sw : kSwitches) {
        for (const absl::string_view key : kKeys) {
          const bool typing = !live && !after_space;
          if (typing && key != "Space") {
            continue;
          }
          SCOPED_TRACE(absl::StrCat("5 keymap=", keymap, " live=", live,
                                    " after_space=", after_space,
                                    " switch=", sw, " key=", key));
          config_.set_use_live_conversion(live);
          Session session(*engine_);
          Start(session, "yamada");
          if (after_space) {
            ASSERT_TRUE(SendKey("Space", &session, &command_));
          }
          if (sw == "kana" || sw == "kana2") {
            ASSERT_TRUE(Toggle(session));
            if (sw == "kana2") {
              ASSERT_TRUE(Toggle(session));
            }
          } else {
            ASSERT_TRUE(SendKey(sw, &session, &command_));
          }
          const std::string shown = GetComposition(command_);
          if (typing) {
            ASSERT_TRUE(SendKey(key, &session, &command_));
            EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
            EXPECT_EQ(GetComposition(command_), "山田");
            EXPECT_LE(Focused(), 0);
            continue;
          }
          ExpectGoesOn(session, key, shown);
          if (IsNext(key)) {
            EXPECT_EQ(Focused(), 0);
            EXPECT_EQ(GetComposition(command_), "山田");
          }
        }
      }
    }
  }
  }
}

// The Kana key twice on a prediction chosen by Tab turns what is shown, as
// on any conversion: all of the prediction, not only what was typed.  Then
// the keys are as anywhere: Space goes to the next candidate, the kanji of
// the list's top, and Esc goes back to the reading, the prediction's.
TEST_F(FirstConvertKeyTest, KanaTwiceOnChosenPrediction) {
  for (const config::Config::SessionKeymap keymap : kKeymaps) {
    keymap_ = keymap;
    for (const bool live : {true, false}) {
      SCOPED_TRACE(absl::StrCat("keymap=", keymap, " live=", live));
      config_.set_use_live_conversion(live);
      Session session(*engine_);
      Start(session, "arigatou");
      ASSERT_TRUE(SendKey("Tab", &session, &command_));
      const std::string predicted = GetComposition(command_);
      ASSERT_NE(predicted, "ありがとう");
      ASSERT_TRUE(absl::StartsWith(predicted, "ありがとう"));
      ASSERT_TRUE(Toggle(session));
      const std::string katakana = japanese::HiraganaToKatakana(predicted);
      EXPECT_EQ(GetComposition(command_), katakana);
      EXPECT_FALSE(command_.output().has_result());
      EXPECT_EQ(Focused(), -1);
      ASSERT_TRUE(Toggle(session));
      EXPECT_EQ(GetComposition(command_), predicted);
      ASSERT_TRUE(Toggle(session));
      ExpectGoesOn(session, "Space", katakana);
      EXPECT_EQ(Focused(), 0);
      ASSERT_TRUE(SendKey("Escape", &session, &command_));
      EXPECT_EQ(GetComposition(command_), predicted);
    }
  }
}

// The same commands as the Kana key twice can be bound to any key. Once
// the prediction is adopted, the next key uses the conversion binding.
TEST_F(FirstConvertKeyTest, CharacterKindOnPredictionFollowsKeymap) {
  config_.set_custom_keymap_table(
      "status\tkey\tcommand\n"
      "Composition\tTab\tPredictAndConvert\n"
      "LiveConversion\tTab\tPredictAndConvert\n"
      "Prediction\tTab\tDisplayAsFullKatakana\n"
      "Conversion\tTab\tDisplayAsHiragana\n");
  for (const auto keymap : {config::Config::MACOS, config::Config::KOTOERI,
                            config::Config::CUSTOM}) {
    keymap_ = keymap;
    const bool custom = keymap == config::Config::CUSTOM;
    for (const bool live : {false, true}) {
      SCOPED_TRACE(absl::StrCat("keymap=", keymap, " live=", live));
      config_.set_use_live_conversion(live);
      Session session(*engine_);
      Start(session, "arigatou");
      ASSERT_TRUE(SendKey("Tab", &session, &command_));
      ASSERT_EQ(command_.output().candidate_window().category(),
                commands::PREDICTION);
      const std::string prediction = GetComposition(command_);
      ASSERT_NE(prediction, "ありがとう");
      ASSERT_TRUE(SendKey(custom ? "Tab" : "Ctrl k", &session, &command_));
      EXPECT_EQ(GetComposition(command_),
                japanese::HiraganaToKatakana(prediction));
      EXPECT_FALSE(command_.output().has_result());
      ASSERT_TRUE(SendKey(custom ? "Tab" : "Ctrl j", &session, &command_));
      EXPECT_EQ(GetComposition(command_), prediction);
      EXPECT_FALSE(command_.output().has_result());
    }
  }
}

// Live conversion on, typing: after the Kana key twice (or Ctrl+J/K),
// Backspace cuts one character, as while typing: the word cut shows its
// reading.  After Space it still goes back to the reading.
TEST_F(FirstConvertKeyTest, BackspaceAfterKindChangedWhileTyping) {
  config_.set_use_live_conversion(true);
  for (const config::Config::SessionKeymap keymap : kKeymaps) {
    keymap_ = keymap;
    for (const int turns : {1, 2, 3}) {
      SCOPED_TRACE(absl::StrCat("keymap=", keymap, " turns=", turns));
      Session session(*engine_);
      Start(session, "kyouhatamasinn");
      for (int i = 0; i < turns; ++i) {
        ASSERT_TRUE(Toggle(session));
      }
      ASSERT_TRUE(SendKey("Backspace", &session, &command_));
      EXPECT_EQ(GetComposition(command_), "今日はたまし");
      EXPECT_FALSE(command_.output().has_result());
    }
    {
      SCOPED_TRACE(absl::StrCat("keymap=", keymap, " Ctrl k"));
      Session session(*engine_);
      Start(session, "kyouhatamasinn");
      ASSERT_TRUE(SendKey("Ctrl k", &session, &command_));
      ASSERT_TRUE(SendKey("Backspace", &session, &command_));
      EXPECT_EQ(GetComposition(command_), "今日はたまし");
    }
  }
}

// Backspace in a conversion cuts the last character of the reading, as the
// Mac's own input does; Esc goes back to the whole reading.  With live
// conversion the words shown stay, the chosen one included; without it the
// reading is shown in kana.
TEST_F(FirstConvertKeyTest, BackspaceInConversion) {
  for (const config::Config::SessionKeymap keymap : kKeymaps) {
    keymap_ = keymap;
    {
      SCOPED_TRACE(absl::StrCat("keymap=", keymap, " live, list open"));
      config_.set_use_live_conversion(true);
      Session session(*engine_);
      Start(session, "kyouhatamasinn");
      ASSERT_TRUE(SendKey("Space", &session, &command_));
      ASSERT_TRUE(SendKey("Backspace", &session, &command_));
      EXPECT_EQ(GetComposition(command_), "今日はたまし");
      EXPECT_FALSE(command_.output().has_result());
      ASSERT_TRUE(SendKey("Backspace", &session, &command_));
      EXPECT_EQ(GetComposition(command_), "今日はたま");
    }
    {
      SCOPED_TRACE(absl::StrCat("keymap=", keymap, " live, first segment"));
      config_.set_use_live_conversion(true);
      Session session(*engine_);
      Start(session, "kyouhatamasinn");
      ASSERT_TRUE(SendKey("Space", &session, &command_));
      ASSERT_TRUE(SendKey("Left", &session, &command_));
      ASSERT_TRUE(SendKey("Backspace", &session, &command_));
      EXPECT_EQ(GetComposition(command_), "今日はたまし");
    }
    {
      SCOPED_TRACE(absl::StrCat("keymap=", keymap, " live, kind changed"));
      config_.set_use_live_conversion(true);
      Session session(*engine_);
      Start(session, "kyouhatamasinn");
      ASSERT_TRUE(SendKey("Space", &session, &command_));
      ASSERT_TRUE(SendKey("Right", &session, &command_));
      ASSERT_TRUE(Toggle(session));
      ASSERT_TRUE(SendKey("Backspace", &session, &command_));
      EXPECT_EQ(GetComposition(command_), "今日はたまし");
    }
    {
      SCOPED_TRACE(absl::StrCat("keymap=", keymap, " live off"));
      config_.set_use_live_conversion(false);
      Session session(*engine_);
      Start(session, "kyouhatamasinn");
      ASSERT_TRUE(SendKey("Space", &session, &command_));
      ASSERT_TRUE(SendKey("Space", &session, &command_));
      ASSERT_TRUE(SendKey("Backspace", &session, &command_));
      EXPECT_EQ(GetComposition(command_), "きょうはたまし");
      EXPECT_FALSE(command_.output().has_result());
    }
    {
      SCOPED_TRACE(absl::StrCat("keymap=", keymap, " Esc"));
      config_.set_use_live_conversion(true);
      Session session(*engine_);
      Start(session, "kyouhatamasinn");
      ASSERT_TRUE(SendKey("Space", &session, &command_));
      ASSERT_TRUE(SendKey("Escape", &session, &command_));
      EXPECT_EQ(GetComposition(command_), "きょうはたましん");
    }
    for (const bool live : {true, false}) {
      SCOPED_TRACE(absl::StrCat("keymap=", keymap, " prediction live=", live));
      config_.set_use_live_conversion(live);
      Session session(*engine_);
      Start(session, "arigatou");
      ASSERT_TRUE(SendKey("Tab", &session, &command_));
      const std::string predicted = GetComposition(command_);
      ASSERT_TRUE(absl::StartsWith(predicted, "ありがとう"));
      ASSERT_NE(predicted, "ありがとう");
      ASSERT_TRUE(SendKey("Space", &session, &command_));
      // Space went on among the predictions; Backspace is as on any
      // prediction: what was typed, its last letter cut.
      ASSERT_TRUE(SendKey("Backspace", &session, &command_));
      EXPECT_EQ(GetComposition(command_), "ありがと");
    }
  }
}

// Tab is no candidate key: while typing with live conversion it predicts,
// and after a kind switched while typing without it, it predicts as before.
TEST_F(FirstConvertKeyTest, TabStillPredicts) {
  for (const config::Config::SessionKeymap keymap : kKeymaps) {
    keymap_ = keymap;
    for (const bool live : {true, false}) {
      SCOPED_TRACE(absl::StrCat("keymap=", keymap, " live=", live));
      config_.set_use_live_conversion(live);
      Session session(*engine_);
      Start(session, "yoroshiku");
      if (!live) {
        ASSERT_TRUE(SendKey("Ctrl k", &session, &command_));
      }
      ASSERT_TRUE(SendKey("Tab", &session, &command_));
      ASSERT_TRUE(command_.output().has_candidate_window());
      EXPECT_EQ(command_.output().candidate_window().category(),
                commands::PREDICTION);
    }
  }
}

// Row 6: without live conversion, a kind switched while typing, then Space:
// the whole reading stays one segment, shown as chosen; Esc goes back to the
// reading, and a new Space is an ordinary one.
TEST_F(FirstConvertKeyTest, KindSwitchedWhileTypingWithoutLive) {
  config_.set_use_live_conversion(false);
  for (const absl::string_view sw : {"kana", "Ctrl k", "F7"}) {
    SCOPED_TRACE(absl::StrCat("6 switch=", sw));
    Session session(*engine_);
    Start(session, "kyouhatamasinn");
    if (sw == "kana") {
      ASSERT_TRUE(Toggle(session));
    } else {
      ASSERT_TRUE(SendKey(sw, &session, &command_));
    }
    ASSERT_EQ(GetComposition(command_), "キョウハタマシン");
    // Space converts the reading, as anywhere.
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    EXPECT_EQ(GetComposition(command_), "今日は他マシン");
    EXPECT_LE(Focused(), 0);
    ASSERT_TRUE(SendKey("Escape", &session, &command_));
    EXPECT_EQ(GetComposition(command_), "きょうはたましん");
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    EXPECT_EQ(GetComposition(command_), "今日は他マシン");
    EXPECT_LE(Focused(), 0);
  }
}

// Row 6, edited after the switch: the text shown is no longer one kind.
// Space converts the reading in hiragana, as an ordinary Space (no list
// without live conversion).
TEST_F(FirstConvertKeyTest, KindSwitchedThenEditedWithoutLive) {
  config_.set_use_live_conversion(false);
  struct Case {
    absl::string_view sw;
    absl::string_view edit;  // Typed on, or a key.
    absl::string_view reading;
  };
  for (const Case& c : std::vector<Case>{
           {"F7", "ta", "やまだた"},
           {"Ctrl k", "ta", "やまだた"},
           {"kana", "ta", "やまだた"},
           {"F7", "Backspace", "やま"},
           {"F7", "Left", "やまだ"},
           {"F10", "ta", "やまだた"},
       }) {
    SCOPED_TRACE(absl::StrCat("6 switch=", c.sw, " edit=", c.edit));
    Session session(*engine_);
    Start(session, "yamada");
    if (c.sw == "kana") {
      ASSERT_TRUE(Toggle(session));
    } else {
      ASSERT_TRUE(SendKey(c.sw, &session, &command_));
    }
    if (c.edit == "ta") {
      InsertCharacterChars(c.edit, &session, &command_);
    } else {
      ASSERT_TRUE(SendKey(c.edit, &session, &command_));
    }
    const std::string edited = GetComposition(command_);
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
    EXPECT_TRUE(absl::StartsWith(
        session.context().composer().GetQueryForConversion(), c.reading))
        << session.context().composer().GetQueryForConversion();
    // Not the switched kind made whole (ヤマダタ for ヤマダた).
    EXPECT_NE(GetComposition(command_), "ヤマダタ");
    EXPECT_NE(GetComposition(command_), "yamadata");
    EXPECT_LE(Focused(), 0) << "shown before: " << edited;
  }
}

// Row 7: live conversion on, the reading shown (Esc back to it from typing
// or from a conversion, digits alone), then Space: the list opens with the
// first chosen.
TEST_F(FirstConvertKeyTest, SpaceOnTheReadingWithLive) {
  config_.set_use_live_conversion(true);
  {
    SCOPED_TRACE("7 digits");
    Session session(*engine_);
    Start(session, "2026");
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
    ASSERT_TRUE(command_.output().has_candidate_window());
    EXPECT_EQ(Focused(), 0);
    ExpectMoves(session, "Space");
  }
  {
    // Esc, then typed on: live conversion shows the text again.
    SCOPED_TRACE("7 escape then typed on");
    Session session(*engine_);
    Start(session, "kyouha");
    ASSERT_TRUE(SendKey("Escape", &session, &command_));
    InsertCharacterChars("tamasinn", &session, &command_);
    const std::string shown = GetComposition(command_);
    ExpectOpensOnShown(session, "Space", shown);
    ExpectMoves(session, "Space");
  }
  {
    // Esc, then F7 on the reading: Space converts it, as on the reading.
    SCOPED_TRACE("7 escape then F7");
    Session session(*engine_);
    Start(session, "kyouhatamasinn");
    ASSERT_TRUE(SendKey("Escape", &session, &command_));
    ASSERT_TRUE(SendKey("F7", &session, &command_));
    ASSERT_EQ(GetComposition(command_), "キョウハタマシン");
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    EXPECT_EQ(GetComposition(command_), "今日は他マシン");
    EXPECT_EQ(Focused(), 0);
    ExpectMoves(session, "Space");
  }
}

// Row 7: live conversion on, Esc back to the reading (from typing, or from
// a conversion), then Space.
TEST_F(FirstConvertKeyTest, SpaceAfterEscapeWithLive) {
  config_.set_use_live_conversion(true);
  for (const bool from_conversion : {false, true}) {
    SCOPED_TRACE(absl::StrCat("7 from_conversion=", from_conversion));
    Session session(*engine_);
    Start(session, "kyouhatamasinn");
    if (from_conversion) {
      ASSERT_TRUE(SendKey("Space", &session, &command_));
    }
    ASSERT_TRUE(SendKey("Escape", &session, &command_));
    ASSERT_EQ(GetComposition(command_), "きょうはたましん");
    ASSERT_TRUE(SendKey("Space", &session, &command_));
    EXPECT_EQ(session.context().state(), ImeContext::CONVERSION);
    ASSERT_TRUE(command_.output().has_candidate_window());
    EXPECT_EQ(command_.output().candidate_window().category(),
              commands::CONVERSION);
    EXPECT_EQ(Focused(), 0);
    const std::string first = GetComposition(command_);
    ExpectMoves(session, "Space");
    EXPECT_NE(GetComposition(command_), first);
  }
}

// Row 9: a click selects the same candidate before and after → ←.
TEST_F(FirstConvertKeyTest, CandidateClicked) {
  for (const bool live : {false, true}) {
    for (const bool moved : {false, true}) {
      SCOPED_TRACE(absl::StrCat("9 live=", live, " moved=", moved));
      config_.set_use_live_conversion(live);
      Session session(*engine_);
      Start(session, "kyouhatamasinn");
      ASSERT_TRUE(SendKey("Space", &session, &command_));
      ASSERT_TRUE(SendKey("Space", &session, &command_));
      ASSERT_TRUE(command_.output().has_candidate_window());
      ASSERT_GT(command_.output().candidate_window().candidate_size(), 3);
      // The 3rd of the first segment's list.
      const commands::CandidateWindow::Candidate third =
          command_.output().candidate_window().candidate(2);
      if (moved) {
        // Moving between segments closes the list.
        ASSERT_TRUE(SendKey("Right", &session, &command_));
        ASSERT_TRUE(SendKey("Left", &session, &command_));
        ASSERT_EQ(Focused(), -1);
      }
      SetSendCommandCommand(commands::SessionCommand::SELECT_CANDIDATE,
                            &command_);
      command_.mutable_input()->mutable_command()->set_id(third.id());
      ASSERT_TRUE(session.SendCommand(&command_));
      ASSERT_EQ(Highlighted(), third.value());
      ASSERT_TRUE(SendKey("Space", &session, &command_));
      EXPECT_EQ(Focused(), 3);
    }
  }
}

// Row 10: reconversion opens the list: the first Space goes down it.
TEST_F(FirstConvertKeyTest, Reconversion) {
  for (const bool live : {false, true}) {
    SCOPED_TRACE(absl::StrCat("10 live=", live));
    config_.set_use_live_conversion(live);
    Session session(*engine_);
    session.SetConfig(config_);
    InitSessionToPrecomposition(&session);
    SetSendCommandCommand(commands::SessionCommand::CONVERT_REVERSE,
                          &command_);
    command_.mutable_input()->mutable_command()->set_text("会議");
    ASSERT_TRUE(session.SendCommand(&command_));
    ASSERT_EQ(session.context().state(), ImeContext::CONVERSION);
    ASSERT_TRUE(command_.output().has_candidate_window());
    ASSERT_EQ(Focused(), 0);
    ExpectMoves(session, "Space");
  }
}

TEST_F(FirstConvertKeyTest, MiddleDotReplacesPendingZAfterChoice) {
  config_.set_use_live_conversion(true);
  config_.set_use_auto_conversion(false);
  config_.set_use_direct_commit(true);
  config_.set_direct_commit_key(config::Config::DIRECT_COMMIT_MIDDLE_DOT);
  Session session(*engine_);
  Start(session, "kyouha");
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  ASSERT_TRUE(SendKey("Space", &session, &command_));
  ASSERT_EQ(GetComposition(command_), "きょうは");
  ASSERT_TRUE(SendKey("z", &session, &command_));
  ASSERT_FALSE(command_.output().has_result());
  ASSERT_TRUE(SendKey("/", &session, &command_));
  EXPECT_EQ(command_.output().result().value(), "きょうは・");
  EXPECT_FALSE(command_.output().has_preedit());
}

}  // namespace mozc::session
