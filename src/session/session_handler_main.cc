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

// session_handler_main.cc
//
// Usage:
// session_handler_main --input input.txt --profile /tmp/mozc
//                      --dictionary oss
//
// session_handler_main --test --input input.txt --profile /tmp/mozc
//
/* Example of input.txt (tsv format)
# Enable IME
SEND_KEY        ON

SET_MOBILE_REQUEST

RESET_CONTEXT
UPDATE_MOBILE_KEYBOARD  QWERTY_MOBILE_TO_HIRAGANA        COMMIT
SWITCH_COMPOSITION_MODE       HIRAGANA

SEND_KEYS       arigatou
SEND_KEY        Enter
# EXPAND_SUGGESTION
# SHOW_OUTPUT
SHOW
SHOW_LOG_BY_VALUE       ございます
SHOW_LOG_BY_VALUE       ございました
*/

#ifdef __APPLE__
#include <TargetConditionals.h>
#endif

#include <cstdint>
#include <cstdio>
#ifdef _WIN32
#include <filesystem>
#endif
#include <iostream>
#include <memory>
#include <ostream>
#include <string>
#include <utility>
#include <vector>

#include "absl/flags/declare.h"
#include "absl/flags/flag.h"
#include "absl/status/status.h"
#include "absl/status/statusor.h"
#include "absl/strings/numbers.h"
#include "base/file_util.h"
#include "base/init_mozc.h"
#include "base/protobuf/message.h"
#include "base/system_util.h"
#include "data_manager/oss/oss_data_manager.h"
#include "data_manager/testing/mock_data_manager.h"
#include "engine/engine.h"
#include "protocol/candidate_window.pb.h"
#include "protocol/commands.pb.h"
#include "session/session_handler_tool.h"

#if defined(__APPLE__) && TARGET_OS_OSX && !defined(TITIQ_VERIFY_INSTANCE)
#include "base/file/temp_dir.h"
#include "zenz/zenz_unix_socket_path.h"

ABSL_DECLARE_FLAG(std::string, log_dir);
#endif

ABSL_DECLARE_FLAG(bool, use_history_rewriter);

ABSL_FLAG(std::string, input, "", "Input file. ");
ABSL_FLAG(std::string, profile, "", "User profile directory");
ABSL_FLAG(std::string, dictionary, "", "Dictionary: 'oss' or 'test'");
ABSL_FLAG(bool, test, false, "Run as a test and quit.");

ABSL_FLAG(bool, retain_test_history, false,
          "Keep learning in a dedicated test profile for a restart probe.");

namespace mozc {
void Show(const commands::Output& output) {
  for (const auto& segment : output.preedit().segment()) {
    std::cout << segment.value() << " ";
  }
  std::cout << "(" << output.preedit().cursor() << ")" << std::endl;
  for (const auto& candidate : output.candidate_window().candidate()) {
    std::cout << candidate.id() << ": " << candidate.value() << std::endl;
  }
}

void ShowLog(const commands::Output& output, const int cand_id) {
  for (const auto& candidate : output.all_candidate_words().candidates()) {
    if (candidate.id() == cand_id) {
      std::cout << candidate.value() << std::endl;
      std::cout << candidate.log() << std::endl;
      return;
    }
  }

  for (const auto& candidate :
       output.removed_candidate_words_for_debug().candidates()) {
    if (candidate.id() == cand_id) {
      std::cout << candidate.value() << std::endl;
      std::cout << candidate.log() << std::endl;
      return;
    }
  }
}

// The CLI adds display commands to the common scenario language.
bool ShowOutput(session::SessionHandlerInterpreter& handler,
                const std::vector<std::string>& args) {
  const std::string& command = args[0];

  if (command == "SHOW_ALL") {
    std::cout << protobuf::Utf8Format(handler.LastOutput()) << std::endl;
    return true;
  }
  if (command == "SHOW_OUTPUT") {
    commands::Output output = handler.LastOutput();
    output.mutable_removed_candidate_words_for_debug()->Clear();
    std::cout << protobuf::Utf8Format(output) << std::endl;
    return true;
  }
  if (command == "SHOW_RESULT") {
    const commands::Output& output = handler.LastOutput();
    std::cout << protobuf::Utf8Format(output.result()) << std::endl;
    return true;
  }
  if (command == "SHOW_CANDIDATES") {
    std::cout << protobuf::Utf8Format(handler.LastOutput().candidate_window())
              << std::endl;
    return true;
  }
  if (command == "SHOW_REMOVED_CANDIDATES") {
    std::cout << protobuf::Utf8Format(
                     handler.LastOutput().removed_candidate_words_for_debug())
              << std::endl;
    return true;
  }
  if (command == "SHOW") {
    Show(handler.LastOutput());
    return true;
  }
  if (command == "SHOW_LOG") {
    uint32_t id;
    if (args.size() == 2 && absl::SimpleAtoi(args[1], &id)) {
      ShowLog(handler.LastOutput(), id);
      return true;
    }
    return false;
  }
  if (command == "SHOW_LOG_BY_VALUE") {
    if (args.size() != 2) return false;
    for (const uint32_t id : handler.GetCandidateIdsByValue(args[1])) {
      ShowLog(handler.LastOutput(), id);
    }
    for (const uint32_t id : handler.GetRemovedCandidateIdsByValue(args[1])) {
      ShowLog(handler.LastOutput(), id);
    }
    return true;
  }

  return false;
}

// Eval synchronizes the previous edit before dispatch. Even a local display
// command must stop on a failed save, without printing its arguments.
absl::StatusOr<bool> RunCommand(session::SessionHandlerInterpreter& handler,
                                const std::vector<std::string>& args,
                                const std::string& line, int line_number) {
  const auto status = handler.Eval(args);
  if (status.ok()) return true;
  if (absl::IsUnavailable(status)) return status;
  if (absl::IsUnimplemented(status) && ShowOutput(handler, args)) return true;
  std::cout << "#" << line_number << ": " << line << std::endl;
  std::cout << "ERROR: " << (absl::IsUnimplemented(status) ? "syntax error"
                                                           : status.message())
            << std::endl;
  return false;
}

// libc++ file streams can report a read error as EOF. Check the underlying
// stream before executing an unterminated line, including on standard input.
std::FILE* OpenInput(const std::string& path) {
#ifdef _WIN32
  return _wfopen(std::filesystem::u8path(path).c_str(), L"r");
#else
  return std::fopen(path.c_str(), "r");
#endif
}

bool ReadLine(std::FILE* input, std::string& line) {
  line.clear();
  int c;
  while ((c = std::getc(input)) != EOF && c != '\n') {
    line.push_back(static_cast<char>(c));
  }
  return c != EOF || (!line.empty() && !std::ferror(input));
}

std::unique_ptr<const DataManager> CreateDataManager(
    const std::string& dictionary) {
  if (dictionary == "oss") {
    return std::make_unique<const oss::OssDataManager>();
  }
  if (dictionary == "mock") {
    return std::make_unique<const testing::MockDataManager>();
  }
  if (!dictionary.empty()) {
    std::cout << "ERROR: Unknown dictionary name: " << dictionary << std::endl;
  }

  return std::make_unique<const oss::OssDataManager>();
}

absl::StatusOr<std::unique_ptr<Engine>> CreateEngine(
    const std::string& dictionary) {
  return Engine::CreateEngine(CreateDataManager(dictionary));
}

}  // namespace mozc

int main(int argc, char** argv) {
#if defined(__APPLE__) && TARGET_OS_OSX && !defined(TITIQ_VERIFY_INSTANCE)
  // This test-only CLI bypasses gtest_main, including in interactive mode.
  // InitMozc opens the log. Supply private defaults before it parses flags,
  // and keep the directory alive until the interpreter finishes cleanup.
  // The verification build already isolates its staged scorer and profile.
  auto sandbox = mozc::TempDirectory::Default().CreateTempDirectory();
  if (!sandbox.ok()) {
    std::cerr << "ERROR: cannot create session sandbox: " << sandbox.status()
              << std::endl;
    return 1;
  }
  mozc::SystemUtil::SetUserProfileDirectory(sandbox->path());
  absl::SetFlag(&FLAGS_log_dir, sandbox->path());
  // Never connect to the installed scorer or launch a child that inherits
  // the caller's pipes. Keep both endpoints independent of --profile.
  mozc::SystemUtil::SetServerDirectoryForTesting(
      mozc::FileUtil::JoinPath(sandbox->path(), "not_installed"));
  mozc::zenz::SetZenzUnixSocketDirectoryForTesting(
      mozc::FileUtil::JoinPath(sandbox->path(), "zenz"));
#endif
  mozc::InitMozc(argv[0], &argc, &argv);
  const std::string profile = absl::GetFlag(FLAGS_profile);
  const bool retain = absl::GetFlag(FLAGS_retain_test_history);
  if (retain &&
      (!absl::GetFlag(FLAGS_test) || profile.empty() ||
       !mozc::FileUtil::FileExists(
            mozc::FileUtil::JoinPath(profile, ".titiq-retention-test"))
            .ok())) {
    std::cerr << "ERROR: retention requires a dedicated test profile\n";
    return 1;
  }
  if (!profile.empty()) {
    if (!mozc::FileUtil::CreateDirectory(profile).ok()) {
      std::cout << "ERROR: Failed to create profile directory: " << profile
                << std::endl;
      return 1;
    }
    mozc::SystemUtil::SetUserProfileDirectory(profile);
  }

  std::string dictionary_name = absl::GetFlag(FLAGS_dictionary);
  const bool is_test = absl::GetFlag(FLAGS_test);
  if (is_test) {
    absl::SetFlag(&FLAGS_use_history_rewriter, true);
    if (dictionary_name.empty()) {
      dictionary_name = "mock";
    }
  }

  auto engine = mozc::CreateEngine(dictionary_name);
  if (!engine.ok()) {
    std::cout << "engine init error" << std::endl;
    return 1;
  }
  using Interpreter = mozc::session::SessionHandlerInterpreter;
  Interpreter handler(*std::move(engine), retain ? Interpreter::kRetainHistory
                                                 : Interpreter::kClearHistory);

  int line_number = 0;
  bool ran_command = false;
  bool is_passed = true;
  const auto run = [&](std::FILE* input) -> absl::Status {
    if (!input) return absl::NotFoundError("Failed to open scenario input");
    std::string line;
    while (mozc::ReadLine(input, line)) {
      ++line_number;
      const auto args = handler.Parse(line);
      if (args.empty()) continue;
      ran_command = true;
      const auto result = mozc::RunCommand(handler, args, line, line_number);
      if (!result.ok()) return result.status();
      is_passed &= *result;
    }
    if (std::ferror(input) || !std::feof(input)) {
      return absl::DataLossError("Failed to read scenario input");
    }
    return absl::OkStatus();
  };

  const std::string filepath = absl::GetFlag(FLAGS_input);
  absl::Status status;
  if (!filepath.empty()) {
    std::unique_ptr<std::FILE, decltype(&std::fclose)> input(
        mozc::OpenInput(filepath), &std::fclose);
    status = run(input.get());
  }
  if (status.ok() && (filepath.empty() || !is_test)) status = run(stdin);
  if (status.ok() && is_test && !ran_command) {
    status = absl::InvalidArgumentError("No scenario commands to test");
  }
  // The last edit has no following input to trigger the usual sync.
  if (status.ok()) status = handler.SyncDataToStorage();
  if (!status.ok()) {
    std::cout << "ERROR: " << status.message() << std::endl;
    return 1;
  }
  if (is_test) {
    std::cout << (is_passed ? "[ PASSED ] " : "[ FAILED ] ")
              << (filepath.empty() ? "(stdin)" : filepath) << std::endl;
    return is_passed ? 0 : 1;
  }
  return 0;
}
