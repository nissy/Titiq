// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/input_source_registration.h"

#include <cstddef>
#include <optional>
#include <string>
#include <vector>

#include "testing/gunit.h"

namespace mozc::mac {
namespace {

constexpr char kId[] = "io.github.nissy.inputmethod.Titiq";

class FakeSystem : public InputSourceSystem {
 public:
  bool has_url = true;
  std::optional<std::string> bundle_id = kId;
  bool register_ok = true;
  std::optional<std::vector<Source>> sources = std::vector<Source>{};
  bool enable_ok = true;
  bool select_ok = true;
  std::vector<std::string> calls;

  bool HasBundleURL() const override { return has_url; }
  std::optional<std::string> BundleID() const override { return bundle_id; }
  bool Register() override {
    calls.push_back("register");
    return register_ok;
  }
  std::optional<std::vector<Source>> List() override {
    calls.push_back("list");
    return sources;
  }
  bool Enable(size_t index) override {
    calls.push_back("enable " + std::to_string(index));
    return enable_ok;
  }
  bool Select(size_t index) override {
    calls.push_back("select " + std::to_string(index));
    return select_ok;
  }
};

InputSourceSystem::Source Titiq(std::optional<bool> enabled, std::optional<bool> selectable) {
  return {kId, enabled, selectable};
}
InputSourceSystem::Source Mode() { return {std::string(kId) + ".base", true, true}; }

using Calls = std::vector<std::string>;

TEST(InputSourceRegistrationTest, DisabledSourceIsEnabledAndSelected) {
  FakeSystem system;
  system.sources = std::vector{Mode(), Titiq(false, true)};
  const RegistrationResult result = RegisterInputSource(system);
  EXPECT_EQ(result.Line(),
            "register=ok id=ok listed=one state=disabled selectable=yes enable=requested "
            "select=ok");
  EXPECT_EQ(result.ExitCode(), 0);
  EXPECT_EQ(system.calls, (Calls{"register", "list", "enable 1", "select 1"}));
}

TEST(InputSourceRegistrationTest, EnabledSourceIsLeftAlone) {
  FakeSystem system;
  system.sources = std::vector{Titiq(true, false), Mode()};
  const RegistrationResult result = RegisterInputSource(system);
  EXPECT_EQ(result.Line(),
            "register=ok id=ok listed=one state=enabled selectable=no enable=not-run "
            "select=not-run");
  EXPECT_EQ(result.ExitCode(), 0);
  EXPECT_EQ(system.calls, (Calls{"register", "list"}));
}

TEST(InputSourceRegistrationTest, FailedSelectionAloneIsNotAFailure) {
  FakeSystem system;
  system.sources = std::vector{Titiq(false, false)};
  system.select_ok = false;
  const RegistrationResult result = RegisterInputSource(system);
  EXPECT_EQ(result.Line(),
            "register=ok id=ok listed=one state=disabled selectable=no enable=requested "
            "select=failed");
  EXPECT_EQ(result.ExitCode(), 0);
}

TEST(InputSourceRegistrationTest, FailedEnableIsAFailure) {
  FakeSystem system;
  system.sources = std::vector{Titiq(false, true)};
  system.enable_ok = false;
  const RegistrationResult result = RegisterInputSource(system);
  EXPECT_EQ(result.enable, "failed");
  EXPECT_EQ(result.select, "ok");  // Asked as before, whatever enable said.
  EXPECT_EQ(result.ExitCode(), 1);
  EXPECT_EQ(system.calls, (Calls{"register", "list", "enable 0", "select 0"}));
}

TEST(InputSourceRegistrationTest, UnknownFlagsAreReportedAndEnableAsBefore) {
  FakeSystem system;
  system.sources = std::vector{Titiq(std::nullopt, std::nullopt)};
  const RegistrationResult result = RegisterInputSource(system);
  EXPECT_EQ(result.Line(),
            "register=ok id=ok listed=one state=unknown selectable=unknown enable=requested "
            "select=ok");
  EXPECT_EQ(result.ExitCode(), 0);
}

TEST(InputSourceRegistrationTest, FailedRegistrationStillLooksUpTheSource) {
  FakeSystem system;
  system.register_ok = false;
  system.sources = std::vector{Titiq(false, true)};
  const RegistrationResult result = RegisterInputSource(system);
  EXPECT_EQ(result.register_step, "failed");
  EXPECT_EQ(result.enable, "requested");
  EXPECT_EQ(result.ExitCode(), 1);
}

TEST(InputSourceRegistrationTest, MissingURLSkipsOnlyTheRegistration) {
  FakeSystem system;
  system.has_url = false;
  system.sources = std::vector{Titiq(false, true)};
  const RegistrationResult result = RegisterInputSource(system);
  EXPECT_EQ(result.register_step, "no-url");
  EXPECT_EQ(result.enable, "requested");
  EXPECT_EQ(result.ExitCode(), 1);
  EXPECT_EQ(system.calls, (Calls{"list", "enable 0", "select 0"}));
}

TEST(InputSourceRegistrationTest, MissingIdentifierStops) {
  for (const std::optional<std::string> &id : {std::optional<std::string>(), std::optional<std::string>("")}) {
    FakeSystem system;
    system.bundle_id = id;
    const RegistrationResult result = RegisterInputSource(system);
    EXPECT_EQ(result.Line(),
              "register=ok id=missing listed=not-run state=not-run selectable=not-run "
              "enable=not-run select=not-run");
    EXPECT_EQ(result.ExitCode(), 1);
    EXPECT_EQ(system.calls, (Calls{"register"}));
  }
}

TEST(InputSourceRegistrationTest, UnreadableListStops) {
  FakeSystem system;
  system.sources = std::nullopt;
  const RegistrationResult result = RegisterInputSource(system);
  EXPECT_EQ(result.listed, "unavailable");
  EXPECT_EQ(result.enable, "not-run");
  EXPECT_EQ(result.ExitCode(), 1);
}

TEST(InputSourceRegistrationTest, MissingSourceStops) {
  FakeSystem system;
  system.sources = std::vector{Mode()};
  const RegistrationResult result = RegisterInputSource(system);
  EXPECT_EQ(result.Line(),
            "register=ok id=ok listed=missing state=not-run selectable=not-run enable=not-run "
            "select=not-run");
  EXPECT_EQ(result.ExitCode(), 1);
  EXPECT_EQ(system.calls, (Calls{"register", "list"}));
}

TEST(InputSourceRegistrationTest, DuplicateActsOnTheFirstAsBeforeAndFails) {
  FakeSystem system;
  system.sources = std::vector{Mode(), Titiq(false, true), Titiq(true, true)};
  const RegistrationResult result = RegisterInputSource(system);
  EXPECT_EQ(result.Line(),
            "register=ok id=ok listed=duplicate state=disabled selectable=yes enable=requested "
            "select=ok");
  EXPECT_EQ(result.ExitCode(), 1);
  EXPECT_EQ(system.calls, (Calls{"register", "list", "enable 1", "select 1"}));
}

}  // namespace
}  // namespace mozc::mac
