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

#include <istream>
#include <memory>
#include <sstream>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

#include "absl/flags/declare.h"
#include "absl/flags/flag.h"
#include "absl/flags/reflection.h"
#include "absl/log/log.h"
#include "absl/status/status.h"
#include "absl/status/statusor.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/str_format.h"
#include "absl/strings/str_replace.h"
#include "base/file_stream.h"
#include "base/file_util.h"
#include "config/config_handler.h"
#include "engine/engine.h"
#include "engine/engine_interface.h"
#include "engine/engine_mock.h"
#include "engine/mock_data_engine_factory.h"
#include "protocol/commands.pb.h"
#include "request/request_test_util.h"
#include "session/session_handler_test_util.h"
#include "session/session_handler_tool.h"
#include "testing/gmock.h"
#include "testing/gunit.h"
#include "testing/mozctest.h"

ABSL_DECLARE_FLAG(bool, use_history_rewriter);

namespace mozc {
namespace {

void SetLegacyInputDefaultsForScenarioTest() {
  config::Config config;
  config::ConfigHandler::GetDefaultConfig(&config);

  // Scenario files are golden tests for the traditional Mozc session behavior.
  // Keep live conversion and punctuation/symbol direct commit disabled unless a
  // scenario explicitly opts into those features.
  config.set_use_live_conversion(false);
  config.set_use_direct_commit(false);
  config.set_direct_commit_key(0);
  config.set_use_zenz_live_correction(false);
  config.set_use_history_suggest(true);
  config.set_use_dictionary_suggest(true);
  config.set_use_realtime_conversion(true);
  // Legacy golden scenarios should not auto-switch on new English presets.
  config.set_enable_english_input_exceptions(false);

  config::ConfigHandler::SetConfig(config);
}

}  // namespace

using ::mozc::session::SessionHandlerInterpreter;
using ::mozc::session::testing::SessionHandlerTestBase;
using ::testing::TestParamInfo;
using ::testing::WithParamInterface;

TEST_F(SessionHandlerTestBase, SyncToolReportsStartAndCompletionFailures) {
  using ::testing::Return;
  auto engine = std::make_unique<MockEngine>();
  ::testing::InSequence ordered;
  EXPECT_CALL(*engine, Sync()).WillOnce(Return(false));
  EXPECT_CALL(*engine, Wait()).WillOnce(Return(true));
  EXPECT_CALL(*engine, Sync()).WillOnce(Return(true));
  EXPECT_CALL(*engine, Wait()).WillOnce(Return(false));
  EXPECT_CALL(*engine, Sync()).WillOnce(Return(true));
  EXPECT_CALL(*engine, Wait()).WillOnce(Return(true));
  session::SessionHandlerTool tool(std::move(engine));
  EXPECT_FALSE(tool.SyncData());
  EXPECT_FALSE(tool.SyncData());
  EXPECT_TRUE(tool.SyncData());
}

TEST_F(SessionHandlerTestBase, SyncFailureStopsScenarioBeforeInput) {
  using ::testing::Return;
  auto delegate = MockDataEngineFactory::Create().value();
  auto engine = std::make_unique<::testing::NiceMock<MockEngine>>();
  EXPECT_CALL(*engine, CreateEngineConverter())
      .WillOnce([&] { return delegate->CreateEngineConverter(); });
  EXPECT_CALL(*engine, Sync()).WillRepeatedly(Return(true));
  EXPECT_CALL(*engine, Wait())
      .WillOnce(Return(false))  // Before the input.
      .WillOnce(Return(true))   // Before clearing history.
      .WillOnce(Return(false))  // Saving the cleared history.
      .WillOnce(Return(true));
  SessionHandlerInterpreter handler(std::move(engine));
  const std::vector<std::string> input = {"SEND_KEYS", "kana"};
  const absl::Status status = handler.Eval(input);
  EXPECT_TRUE(absl::IsUnavailable(status));
  EXPECT_EQ(status.message().find(input[1]), std::string::npos);
  EXPECT_FALSE(handler.LastOutput().has_preedit());
  EXPECT_TRUE(absl::IsUnavailable(handler.Eval({"CLEAR_USER_PREDICTION"})));
  EXPECT_TRUE(handler.Eval(input).ok());
  EXPECT_TRUE(handler.LastOutput().has_preedit());
}

class SessionHandlerScenarioTestBase : public SessionHandlerTestBase {
 protected:
  void SetUp() override {
    flagsaver_ = std::make_unique<absl::FlagSaver>();

    // Make sure to include history rewriter for testing.
    absl::SetFlag(&FLAGS_use_history_rewriter, true);

    // Note that singleton Config instance is backed up and restored
    // by SessionHandlerTestBase's SetUp and TearDown methods.
    SessionHandlerTestBase::SetUp();

    SetLegacyInputDefaultsForScenarioTest();

    std::unique_ptr<EngineInterface> engine =
        MockDataEngineFactory::Create().value();
    handler_ = std::make_unique<SessionHandlerInterpreter>(std::move(engine));
  }

  void TearDown() override {
    handler_.reset();
    SessionHandlerTestBase::TearDown();
    flagsaver_.reset(nullptr);
  }

  std::unique_ptr<SessionHandlerInterpreter> handler_;
  std::unique_ptr<absl::FlagSaver> flagsaver_;
};

class SessionHandlerScenarioTest : public SessionHandlerScenarioTestBase,
                                   public WithParamInterface<const char*> {
 public:
  static std::string GetTestName(
      const ::testing::TestParamInfo<ParamType>& info) {
    return absl::StrReplaceAll(
        FileUtil::Basename(FileUtil::NormalizeDirectorySeparator(info.param)),
        {{".", "_"}});
  }
};

// Tests should be passed.
const char* kScenarioFileList[] = {
#define DATA_DIR "test/session/scenario/"
    DATA_DIR "auto_partial_suggestion.txt",
    DATA_DIR "b12751061_scenario.txt",
    DATA_DIR "b16123009_scenario.txt",
    DATA_DIR "b18112966_scenario.txt",
    DATA_DIR "b7132535_scenario.txt",
    DATA_DIR "b7548679_scenario.txt",
    DATA_DIR "b8690065_scenario.txt",
    DATA_DIR "b8703702_scenario.txt",
    DATA_DIR "change_request.txt",
    DATA_DIR "clear_user_prediction.txt",
    DATA_DIR "commit.txt",
    DATA_DIR "commit_by_space.txt",
    DATA_DIR "composing_alphanumeric.txt",
    DATA_DIR "composition_display_as.txt",
    DATA_DIR "composition_itchome.txt",
    DATA_DIR "conversion.txt",
    DATA_DIR "conversion_display_as.txt",
    DATA_DIR "conversion_with_history_segment.txt",
    DATA_DIR "conversion_with_long_history_segments.txt",
    DATA_DIR "convert_from_full_ascii_to_t13n.txt",
    DATA_DIR "convert_from_full_katakana_to_t13n.txt",
    DATA_DIR "convert_from_half_ascii_to_t13n.txt",
    DATA_DIR "convert_from_half_katakana_to_t13n.txt",
    DATA_DIR "convert_from_hiragana_to_t13n.txt",
    DATA_DIR "delete_history.txt",
    DATA_DIR "description.txt",
    DATA_DIR "desktop_t13n_candidates.txt",
    DATA_DIR "domain_suggestion.txt",
#if !defined(__APPLE__)
    // "InputModeX" commands are not supported on Mac.
    // Mac: We do not have the way to change the mode indicator from IME.
    DATA_DIR "input_mode.txt",
#endif  // !__APPLE__
    DATA_DIR "handwriting.txt",
    DATA_DIR "insert_characters.txt",
    DATA_DIR "mobile_partial_variant_candidates.txt",
    DATA_DIR "on_off_cancel.txt",
    DATA_DIR "partial_suggestion.txt",
    DATA_DIR "pending_character.txt",
    DATA_DIR "predict_and_convert.txt",
    DATA_DIR "reconvert.txt",
    DATA_DIR "revert.txt",
    DATA_DIR "segment_focus.txt",
    DATA_DIR "segment_width.txt",
    DATA_DIR "suggest_after_zero_query.txt",
    DATA_DIR "switch_kana_type.txt",
    DATA_DIR "t13n_negative_number.txt",
    DATA_DIR "t13n_rewriter_twice.txt",
    DATA_DIR "toggle_flick_hiragana_preedit_a.txt",
    DATA_DIR "toggle_flick_hiragana_preedit_ka.txt",
    DATA_DIR "toggle_flick_hiragana_preedit_sa.txt",
    DATA_DIR "toggle_flick_hiragana_preedit_ta.txt",
    DATA_DIR "toggle_flick_hiragana_preedit_na.txt",
    DATA_DIR "toggle_flick_hiragana_preedit_ha.txt",
    DATA_DIR "toggle_flick_hiragana_preedit_ma.txt",
    DATA_DIR "toggle_flick_hiragana_preedit_ya.txt",
    DATA_DIR "toggle_flick_hiragana_preedit_ra.txt",
    DATA_DIR "toggle_flick_hiragana_preedit_wa.txt",
    DATA_DIR "toggle_flick_hiragana_preedit_symbol.txt",
    DATA_DIR "transliterations_f10.txt",
    DATA_DIR "transliterations_f9.txt",
    DATA_DIR "twelvekeys_switch_inputmode_scenario.txt",
    DATA_DIR "twelvekeys_toggle_flick_alphabet_scenario.txt",
    DATA_DIR "twelvekeys_toggle_hiragana_preedit_scenario_a.txt",
    DATA_DIR "twelvekeys_toggle_hiragana_preedit_scenario_ka.txt",
    DATA_DIR "twelvekeys_toggle_hiragana_preedit_scenario_sa.txt",
    DATA_DIR "twelvekeys_toggle_hiragana_preedit_scenario_ta.txt",
    DATA_DIR "twelvekeys_toggle_hiragana_preedit_scenario_na.txt",
    DATA_DIR "twelvekeys_toggle_hiragana_preedit_scenario_ha.txt",
    DATA_DIR "twelvekeys_toggle_hiragana_preedit_scenario_ma.txt",
    DATA_DIR "twelvekeys_toggle_hiragana_preedit_scenario_ya.txt",
    DATA_DIR "twelvekeys_toggle_hiragana_preedit_scenario_ra.txt",
    DATA_DIR "twelvekeys_toggle_hiragana_preedit_scenario_wa.txt",
    DATA_DIR "twelvekeys_toggle_hiragana_preedit_scenario_symbol.txt",
    DATA_DIR "undo.txt",
    DATA_DIR "undo_partial_commit.txt",
    DATA_DIR "undo_learning_after_input.txt",
    DATA_DIR "zero_query_suggestion.txt",
#undef DATA_DIR
};

INSTANTIATE_TEST_SUITE_P(SessionHandlerScenarioParameters,
                         SessionHandlerScenarioTest,
                         ::testing::ValuesIn(kScenarioFileList),
                         SessionHandlerScenarioTest::GetTestName);

absl::Status RunScenario(SessionHandlerInterpreter& handler, std::istream& input,
                         const commands::Request* request) {
  if (auto status = handler.ClearAll(); !status.ok()) return status;
  if (request) handler.SetRequest(*request);
  std::string line;
  int line_number = 0;
  while (std::getline(input, line)) {
    ++line_number;
    const auto args = handler.Parse(line);
    if (args.empty()) continue;
    const absl::Status status = handler.Eval(args);
    if (status.ok()) continue;
    // Stop before the next command and keep input text out of sync errors.
    if (absl::IsUnavailable(status)) return status;
    SCOPED_TRACE(absl::StrFormat("Line %d", line_number));
    ADD_FAILURE() << line << "\n" << status.message();
  }
  // There is no next command to flush the last edit.
  return handler.SyncDataToStorage();
}

void RunScenarioFile(SessionHandlerInterpreter& handler, const char* file,
                     const commands::Request* request = nullptr) {
  ASSERT_OK_AND_ASSIGN(const std::string path,
                       mozc::testing::GetSourceFile({"data", file}));
  SCOPED_TRACE(path);
  LOG(INFO) << "Testing " << FileUtil::Basename(path);
  InputFileStream input(path);
  ASSERT_TRUE(input.is_open());
  ASSERT_OK(RunScenario(handler, input, request));
}

TEST_P(SessionHandlerScenarioTest, TestImplBase) {
  RunScenarioFile(*handler_, GetParam());
}

class SessionHandlerScenarioTestForRequest
    : public SessionHandlerScenarioTestBase,
      public WithParamInterface<std::tuple<const char*, commands::Request>> {
 public:
  static std::string GetTestName(
      const ::testing::TestParamInfo<ParamType>& info) {
    return absl::StrCat(
        info.index, "_",
        absl::StrReplaceAll(
            FileUtil::Basename(
                FileUtil::NormalizeDirectorySeparator(std::get<0>(info.param))),
            {{".", "_"}}));
  }
};

const char* kScenariosForExperimentParams[] = {
#define DATA_DIR "test/session/scenario/"
    DATA_DIR "mobile_apply_user_segment_history_rewriter.txt",
    DATA_DIR "mobile_delete_history.txt",
    DATA_DIR "mobile_preedit.txt",
    DATA_DIR "mobile_qwerty_transliteration_scenario.txt",
    DATA_DIR "mobile_revert_user_history_learning.txt",
    DATA_DIR "mobile_switch_composition_mode.txt",
    DATA_DIR "mobile_t13n_candidates.txt",
    DATA_DIR "mobile_zero_query.txt",
#undef DATA_DIR
};

commands::Request GetMobileRequest() {
  commands::Request request = commands::Request::default_instance();
  request_test_util::FillMobileRequest(&request);
  return request;
}

// Makes sure that the results are not changed by experiment params.
INSTANTIATE_TEST_SUITE_P(
    TestForExperimentParams, SessionHandlerScenarioTestForRequest,
    ::testing::Combine(::testing::ValuesIn(kScenariosForExperimentParams),
                       ::testing::Values(GetMobileRequest())),
    SessionHandlerScenarioTestForRequest::GetTestName);

TEST_P(SessionHandlerScenarioTestForRequest, TestImplBase) {
  RunScenarioFile(*handler_, std::get<0>(GetParam()), &std::get<1>(GetParam()));
}

TEST_F(SessionHandlerTestBase, SyncFailureStopsMidScenarioAndAfterLastInput) {
  using ::testing::Return;
  const auto request = GetMobileRequest();
  for (const bool last : {false, true}) {
    SCOPED_TRACE(last);
    SetLegacyInputDefaultsForScenarioTest();
    auto delegate = MockDataEngineFactory::Create().value();
    auto engine = std::make_unique<::testing::NiceMock<MockEngine>>();
    EXPECT_CALL(*engine, CreateEngineConverter())
        .WillOnce([&] { return delegate->CreateEngineConverter(); });
    EXPECT_CALL(*engine, Sync()).WillRepeatedly(Return(true));
    EXPECT_CALL(*engine, Wait())
        .WillOnce(Return(true))    // Initial clear.
        .WillOnce(Return(true))    // Before the first command.
        .WillOnce(Return(false));  // Before the next command or at EOF.
    SessionHandlerInterpreter handler(std::move(engine));
    std::istringstream input(
        last ? "SEND_KEYS\tkana\n# trailing comment\n"
             : "SEND_KEYS\tkana\nSEND_KEYS\tunrun\nRESET_CONTEXT\n");
    const auto status = RunScenario(handler, input, last ? &request : nullptr);
    EXPECT_TRUE(absl::IsUnavailable(status));
    EXPECT_EQ(status.message().find("kana"), std::string::npos);
    EXPECT_EQ(status.message().find("unrun"), std::string::npos);
    EXPECT_EQ(handler.LastOutput().preedit().cursor(), 2);
    EXPECT_EQ(input.eof(), last);
  }
}
}  // namespace mozc
