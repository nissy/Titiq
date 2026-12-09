// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
//
// PROTOTYPE (zenz verify, not for the product). Converts readings as
// quality_regression_main does (the converter's first candidates), with an
// optional surface prefix the path must start with. One request per line on
// stdin, "<reading>\t<prefix>" (the prefix may be empty); one answer per line
// on stdout:
//   <value>\t<applied>\t<no_path>\t<unsupported>\t<constrain_us>\t<total_us>\t
//   <candidates chosen below the first>
// tools/zenz_verify_proto/run.py drives it.

#include <chrono>
#include <cstdint>
#include <iostream>
#include <memory>
#include <string>
#include <vector>

#include "absl/flags/flag.h"
#include "absl/log/check.h"
#include "absl/log/log.h"
#include "absl/status/statusor.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/str_split.h"
#include "base/file/temp_dir.h"
#include "base/init_mozc.h"
#include "base/japanese_util.h"
#include "base/system_util.h"
#include "composer/composer.h"
#include "composer/table.h"
#include "converter/converter_interface.h"
#include "converter/immutable_converter.h"
#include "converter/segments.h"
#include "engine/engine.h"
#include "engine/eval_engine_factory.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "request/conversion_request.h"

ABSL_FLAG(std::string, data_file, "", "engine data file");
ABSL_FLAG(std::string, data_type, "oss", "engine data type");
ABSL_FLAG(bool, dump, false, "print the segments and candidates to stderr");

int main(int argc, char** argv) {
  mozc::InitMozc(argv[0], &argc, &argv);
  absl::StatusOr<mozc::TempDirectory> temp_dir =
      mozc::TempDirectory::Default().CreateTempDirectory();
  CHECK_OK(temp_dir);
  mozc::SystemUtil::SetUserProfileDirectory(temp_dir->path());

  absl::StatusOr<std::unique_ptr<mozc::Engine>> engine = mozc::CreateEvalEngine(
      absl::GetFlag(FLAGS_data_file), absl::GetFlag(FLAGS_data_type));
  CHECK_OK(engine);
  const mozc::ConverterInterface& converter = *(*engine)->GetConverter();

  const mozc::commands::Request request;
  mozc::config::Config config;
  config.set_use_typing_correction(true);
  auto table = std::make_shared<mozc::composer::Table>();

  std::string line;
  while (std::getline(std::cin, line)) {
    std::vector<std::string> cols = absl::StrSplit(line, '\t');
    cols.resize(3);
    mozc::SurfacePrefixConstraint constraint;
    constraint.prefix = cols[1];
    constraint.keep_kanji_words = cols[2] == "keep";
    mozc::SurfacePrefixOutcome outcome = mozc::SurfacePrefixOutcome::kNotAsked;

    const auto start = std::chrono::steady_clock::now();
    mozc::Segments segments;
    mozc::composer::Composer composer(table, request, config);
    composer.SetPreeditTextForTestOnly(cols[0]);
    const mozc::ConversionRequest conv_req =
        mozc::ConversionRequestBuilder()
            .SetComposer(composer)
            .SetRequestView(request)
            .SetConfigView(config)
            .Build();
    std::string value;
    const bool converted =
        converter.StartConversionWithSurfacePrefix(conv_req, constraint,
                                                   &segments, &outcome);
    if (converted && absl::GetFlag(FLAGS_dump)) {
      for (const mozc::Segment& segment : segments.conversion_segments()) {
        std::cerr << "[" << segment.key() << "]";
        for (size_t c = 0; c < segment.candidates_size() && c < 12; ++c) {
          std::cerr << " " << segment.candidate(c).value << "("
                    << segment.candidate(c).lid << ")";
        }
        std::cerr << std::endl;
      }
    }
    // Converter::StartConversionWithSurfacePrefix puts the candidate that
    // goes on with the prefix first.
    if (converted) {
      for (const mozc::Segment& segment : segments.conversion_segments()) {
        if (segment.candidates_size() == 0) break;
        absl::StrAppend(&value, segment.candidate(0).value);
      }
    }
    const int64_t total_us =
        std::chrono::duration_cast<std::chrono::microseconds>(
            std::chrono::steady_clock::now() - start)
            .count();
    using Outcome = mozc::SurfacePrefixOutcome;
    std::cout << value << '\t' << (outcome == Outcome::kApplied) << '\t'
              << (outcome == Outcome::kNoPath) << '\t'
              << (outcome == Outcome::kUnsupported) << '\t' << 0 << '\t'
              << total_us << '\t' << 0 << '\t'
              << (outcome == Outcome::kKeptWord) << std::endl;
  }
  return 0;
}
