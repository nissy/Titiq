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


#ifdef _WIN32
#include <crtdbg.h>
#endif  // _WIN32

#ifdef __APPLE__
#include <TargetConditionals.h>
#endif  // __APPLE__

#include <cstddef>
#include <string>

#include "absl/flags/declare.h"
#include "absl/flags/flag.h"
#include "absl/log/check.h"
#include "absl/status/statusor.h"
#include "base/file/temp_dir.h"
#include "base/file_util.h"
#include "base/init_mozc.h"
#include "base/system_util.h"
#include "testing/benchmark.h"
#include "testing/gunit.h"
#include "zenz/zenz_unix_socket_path.h"

ABSL_DECLARE_FLAG(std::string, log_dir);

int main(int argc, char** argv) {
  // TODO(yukawa, team): Implement b/2805528 so that you can specify any option
  // given by gunit.
#ifdef GTEST_HAS_ABSL
  // Skip passing a usage if GoogleTest is built with Abseil, GoogleTest will
  // provide its own usage in this configuration.
  const char* usage = nullptr;
#else   // !GTEST_HAS_ABSL
  const char* usage = argv[0];
#endif  // GTEST_HAS_ABSL
  // Google Benchmark defaults an empty filter to all registered benchmarks.
  // Strip benchmark flags before passing argv to Mozc and GoogleTest.
  benchmark::SetBenchmarkFilter("");
  benchmark::Initialize(&argc, argv);
  const bool run_benchmarks = !benchmark::GetBenchmarkFilter().empty();

  // Tests and benchmarks must not read the installed IME's user profile nor
  // write to its default log directory (e.g. ~/Library/Logs/Mozc on macOS,
  // which does not follow $HOME). Both point to a temporary directory under
  // TEST_TMPDIR, which is removed when the tests finish. This has to happen
  // before InitMozc, which opens the log file. --log_dir on the command line
  // still takes precedence, and fixtures such as TestWithTempUserProfile
  // replace the profile directory for each test.
  absl::StatusOr<mozc::TempDirectory> test_profile =
      mozc::TempDirectory::Default().CreateTempDirectory();
  CHECK_OK(test_profile);
  mozc::SystemUtil::SetUserProfileDirectory(test_profile->path());
  absl::SetFlag(&FLAGS_log_dir, test_profile->path());
#if defined(__APPLE__) && TARGET_OS_OSX
  // Nor may they reach the installed IME's processes. The server directory
  // points to a directory that does not exist, so that nothing installed can
  // be launched (e.g. the Zenz scorer that CreateZenzClient() launches on
  // demand), and the Zenz socket moves away from the installed scorer's fixed
  // path under /tmp. Tests that need a scorer endpoint create their own.
  mozc::SystemUtil::SetServerDirectoryForTesting(
      mozc::FileUtil::JoinPath(test_profile->path(), "not_installed"));
  mozc::zenz::SetZenzUnixSocketDirectoryForTesting(
      mozc::FileUtil::JoinPath(test_profile->path(), "zenz"));
#endif  // __APPLE__ && TARGET_OS_OSX
  mozc::InitMozc(usage, &argc, &argv);
  testing::InitGoogleTest(&argc, argv);

#ifdef _WIN32
  _CrtSetReportMode(_CRT_ASSERT, _CRTDBG_MODE_FILE | _CRTDBG_MODE_DEBUG);
  _CrtSetReportFile(_CRT_ASSERT, _CRTDBG_FILE_STDERR);
#endif  // _WIN32

  // Without this flag, ::RaiseException makes the job stuck.
  // See b/2805521 for details.
  GTEST_FLAG_SET(catch_exceptions, true);

  const int result = RUN_ALL_TESTS();
  if (result != 0) {
    return result;
  }
  if (run_benchmarks) {
    // A mistyped filter must not silently produce a successful measurement.
    const std::size_t count = benchmark::RunSpecifiedBenchmarks();
    benchmark::Shutdown();
    return count == 0 ? 1 : 0;
  }
  return 0;
}

