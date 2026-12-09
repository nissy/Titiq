// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
//
// PROTOTYPE (zenz verify, not for the product). Converts readings as
// quality_regression_main does (the converter's first candidates), with an
// optional surface prefix the path must start with. One request per line on
// stdin, "<reading>\t<prefix>" (the prefix may be empty); one answer per line
// on stdout:
//   <value>\t<applied>\t<no_path>\t<unsupported>\t<constrain_us>\t<total_us>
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
    cols.resize(2);
    mozc::ZenzProtoPrefixState& proto = mozc::ZenzProtoPrefix();
    proto = mozc::ZenzProtoPrefixState();
    proto.prefix = cols[1];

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
    if (converter.StartConversion(conv_req, &segments)) {
      for (size_t i = 0; i < segments.segments_size();) {
        const mozc::Segment& segment = segments.segment(i);
        if (segment.candidates_size() == 0) break;
        absl::StrAppend(&value, segment.candidate(0).value);
        i += segment.candidate(0).effective_converted_segment_count();
      }
    }
    const int64_t total_us =
        std::chrono::duration_cast<std::chrono::microseconds>(
            std::chrono::steady_clock::now() - start)
            .count();
    std::cout << value << '\t' << proto.applied << '\t' << proto.no_path
              << '\t' << proto.unsupported << '\t'
              << proto.constrain_ns / 1000 << '\t' << total_us << std::endl;
    proto = mozc::ZenzProtoPrefixState();
  }
  return 0;
}
