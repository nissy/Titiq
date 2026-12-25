// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// Runs ZenzVerifyFixer with the product's converter and scorer client, for
// tools/zenz_verify_proto/run.py --product. Reads "key<TAB>left context"
// lines; writes "value<TAB>stop<TAB>verifies<TAB>fixes<TAB>total us<TAB>
// verify us (comma separated)<TAB>convert us (comma separated)".

#include <chrono>
#include <cstdint>
#include <iostream>
#include <memory>
#include <optional>
#include <string>
#include <vector>

#include "absl/flags/flag.h"
#include "absl/log/check.h"
#include "absl/status/statusor.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/str_join.h"
#include "absl/strings/str_split.h"
#include "base/file/temp_dir.h"
#include "base/init_mozc.h"
#include "base/system_util.h"
#include "base/util.h"
#include "composer/composer.h"
#include "composer/table.h"
#include "converter/converter_interface.h"
#include "converter/segments.h"
#include "converter/surface_prefix_constraint.h"
#include "engine/engine.h"
#include "engine/eval_engine_factory.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "request/conversion_request.h"
#include "session/zenz_confidence_gate.h"
#include "session/zenz_live_corrector.h"
#include "session/zenz_prompt_builder.h"
#include "session/zenz_unix_socket_client.h"
#include "session/zenz_verify_fixer.h"

ABSL_FLAG(std::string, data_file, "", "engine data file");
ABSL_FLAG(std::string, data_type, "oss", "engine data type");
ABSL_FLAG(std::string, socket, "", "scorer socket");
ABSL_FLAG(int32_t, left_context_chars, 24, "left context characters");
ABSL_FLAG(std::string, profile, "", "Zenz profile condition");
ABSL_FLAG(std::string, topic, "", "Zenz topic condition");
ABSL_FLAG(std::string, style, "", "Zenz style condition");

namespace mozc {
namespace {

using session::ZenzVerifyFixer;

int64_t MicrosSince(std::chrono::steady_clock::time_point start) {
  return std::chrono::duration_cast<std::chrono::microseconds>(
             std::chrono::steady_clock::now() - start)
      .count();
}

const char* StopName(ZenzVerifyFixer::Stop stop) {
  switch (stop) {
    case ZenzVerifyFixer::Stop::kNone: return "none";
    case ZenzVerifyFixer::Stop::kPassed: return "passed";
    case ZenzVerifyFixer::Stop::kMaxFixes: return "max_fixes";
    case ZenzVerifyFixer::Stop::kSameConstraint: return "same_constraint";
    case ZenzVerifyFixer::Stop::kNoPath: return "no_path";
    case ZenzVerifyFixer::Stop::kKeptWord: return "kept_word";
    case ZenzVerifyFixer::Stop::kScoreWorse: return "score_worse";
    case ZenzVerifyFixer::Stop::kFailed: return "failed";
  }
  return "?";
}

int Run() {
  absl::StatusOr<TempDirectory> temp_dir =
      TempDirectory::Default().CreateTempDirectory();
  CHECK_OK(temp_dir);
  SystemUtil::SetUserProfileDirectory(temp_dir->path());
  absl::StatusOr<std::unique_ptr<Engine>> engine = CreateEvalEngine(
      absl::GetFlag(FLAGS_data_file), absl::GetFlag(FLAGS_data_type));
  CHECK_OK(engine);
  const ConverterInterface& converter = *(*engine)->GetConverter();
  session::ZenzUnixSocketClient zenz(absl::GetFlag(FLAGS_socket));
  const session::ZenzPromptBuilder prompt_builder;

  const commands::Request request;
  config::Config config;
  config.set_use_typing_correction(true);
  auto table = std::make_shared<composer::Table>();

  std::string line;
  while (std::getline(std::cin, line)) {
    std::vector<std::string> cols = absl::StrSplit(line, '\t');
    cols.resize(2);
    const std::string& key = cols[0];
    std::string context = cols[1];
    const size_t context_chars = Util::CharsLen(context);
    const size_t keep_chars = absl::GetFlag(FLAGS_left_context_chars);
    if (context_chars > keep_chars) {
      context = std::string(
          Util::Utf8SubString(context, context_chars - keep_chars));
    }
    const bool has_context = !context.empty();
    const bool keep_kanji_words =
        Util::CharsLen(key) <= session::kZenzConfidenceShortKeyChars &&
        !has_context;
    session::ZenzPromptOptions prompt_options;
    prompt_options.left_context = context;
    prompt_options.profile = absl::GetFlag(FLAGS_profile);
    prompt_options.topic = absl::GetFlag(FLAGS_topic);
    prompt_options.style = absl::GetFlag(FLAGS_style);
    const std::string prompt = prompt_builder.Build(key, prompt_options);

    composer::Composer composer(table, request, config);
    composer.SetPreeditTextForTestOnly(key);
    const ConversionRequest conversion_request =
        ConversionRequestBuilder()
            .SetComposer(composer)
            .SetRequestView(request)
            .SetConfigView(config)
            .Build();
    // Of the last conversion.
    ZenzVerifyFixer::Readings readings;
    auto convert = [&](const SurfacePrefixConstraint* constraint,
                       SurfacePrefixOutcome* outcome) {
      Segments segments;
      const bool ok =
          constraint == nullptr
              ? converter.StartConversion(conversion_request, &segments)
              : converter.StartConversionWithSurfacePrefix(
                    conversion_request, *constraint, &segments, outcome);
      std::string value;
      readings.clear();
      if (ok) {
        for (const Segment& segment : segments.conversion_segments()) {
          if (segment.candidates_size() == 0) break;
          const converter::Candidate& top = segment.candidate(0);
          absl::StrAppend(&value, top.value);
          readings.push_back(
              {std::string(segment.key()), top.value,
               top.key.empty() ? segment.key().size() : top.key.size()});
        }
      }
      return value;
    };

    const auto start = std::chrono::steady_clock::now();
    std::vector<int64_t> verify_us, convert_us;
    auto t = std::chrono::steady_clock::now();
    ZenzVerifyFixer fixer(
        convert(nullptr, nullptr),
        session::ZenzConfidenceMarginFor(key, has_context));
    fixer.SupplyReadings(readings);
    convert_us.push_back(MicrosSince(t));
    while (!fixer.done()) {
      const ZenzVerifyFixer::Step step = fixer.NextStep();
      t = std::chrono::steady_clock::now();
      if (step.kind == ZenzVerifyFixer::Step::Kind::kVerify) {
        session::ZenzLiveRequest zenz_request;
        zenz_request.key = key;
        zenz_request.prompt = prompt;
        zenz_request.verify = true;
        zenz_request.verify_target = step.text;
        zenz_request.timeout_msec = 2000;
        session::ZenzLiveResponse response = zenz.Convert(zenz_request);
        verify_us.push_back(MicrosSince(t));
        if (response.ok) {
          fixer.OnVerified(std::move(response.tokens));
        } else {
          std::cerr << "verify failed: " << response.debug << std::endl;
          fixer.OnVerified(std::nullopt);
        }
      } else if (step.kind == ZenzVerifyFixer::Step::Kind::kConvert) {
        const auto constraint = fixer.SuggestionConstraint(keep_kanji_words);
        SurfacePrefixOutcome outcome = SurfacePrefixOutcome::kNotAsked;
        ZenzVerifyFixer::ConversionResult result;
        result.value = convert(&constraint, &outcome);
        result.applied = outcome == SurfacePrefixOutcome::kApplied;
        result.readings = readings;
        result.kept_word = outcome == SurfacePrefixOutcome::kKeptWord;
        convert_us.push_back(MicrosSince(t));
        if (outcome == SurfacePrefixOutcome::kKeepSpelling) {
          fixer.OnKeptSpelling();
        } else {
          fixer.OnConverted(result);
        }
      } else {
        break;
      }
    }
    std::cout << fixer.sentence() << '\t' << StopName(fixer.stop()) << '\t'
              << fixer.verifies() << '\t' << fixer.fixes() << '\t'
              << MicrosSince(start) << '\t' << absl::StrJoin(verify_us, ",")
              << '\t' << absl::StrJoin(convert_us, ",") << std::endl;
  }
  return 0;
}

}  // namespace
}  // namespace mozc

int main(int argc, char** argv) {
  mozc::InitMozc(argv[0], &argc, &argv);
  return mozc::Run();
}
