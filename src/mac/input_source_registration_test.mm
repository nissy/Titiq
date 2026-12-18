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
  // Every installed source with its identifier; List keeps those with the
  // identifier asked for, as TISCreateInputSourceList does. nullopt: no list
  // returned.
  struct Entry {
    std::string id;
    Source source;
  };
  std::optional<std::vector<Entry>> sources = std::vector<Entry>{};
  bool enable_ok = true;
  bool select_ok = true;
  std::vector<std::string> calls;

  bool HasBundleURL() const override { return has_url; }
  std::optional<std::string> BundleID() const override { return bundle_id; }
  bool Register() override {
    calls.push_back("register");
    return register_ok;
  }
  std::optional<std::vector<Source>> List(const std::string &source_id) override {
    calls.push_back("list " + source_id);
    if (!sources.has_value()) {
      return std::nullopt;
    }
    std::vector<Source> matched;
    for (const Entry &entry : *sources) {
      if (entry.id == source_id) {
        matched.push_back(entry.source);
      }
    }
    return matched;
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

FakeSystem::Entry Titiq(std::optional<bool> enabled, std::optional<bool> selectable) {
  return {kId, {enabled, selectable}};
}
FakeSystem::Entry Mode() { return {std::string(kId) + ".base", {true, true}}; }

using Calls = std::vector<std::string>;

TEST(InputSourceRegistrationTest, DisabledSourceIsEnabledAndSelected) {
  FakeSystem system;
  system.sources = std::vector{Mode(), Titiq(false, true)};
  const RegistrationResult result = RegisterInputSource(system);
  EXPECT_EQ(result.Line(),
            "register=ok id=ok listed=one state=disabled selectable=yes enable=requested "
            "select=ok");
  EXPECT_EQ(result.ExitCode(), 0);
  EXPECT_EQ(system.calls, (Calls{"register", "list " + std::string(kId), "enable 0", "select 0"}));
}

TEST(InputSourceRegistrationTest, EnabledSourceIsLeftAlone) {
  FakeSystem system;
  system.sources = std::vector{Titiq(true, false), Mode()};
  const RegistrationResult result = RegisterInputSource(system);
  EXPECT_EQ(result.Line(),
            "register=ok id=ok listed=one state=enabled selectable=no enable=not-run "
            "select=not-run");
  EXPECT_EQ(result.ExitCode(), 0);
  EXPECT_EQ(system.calls, (Calls{"register", "list " + std::string(kId)}));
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
  EXPECT_EQ(system.calls, (Calls{"register", "list " + std::string(kId), "enable 0", "select 0"}));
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
  EXPECT_EQ(system.calls, (Calls{"list " + std::string(kId), "enable 0", "select 0"}));
}

TEST(InputSourceRegistrationTest, MissingIdentifierStops) {
  FakeSystem system;
  system.bundle_id = std::nullopt;
  const RegistrationResult result = RegisterInputSource(system);
  EXPECT_EQ(result.Line(),
            "register=ok id=missing listed=not-run state=not-run selectable=not-run "
            "enable=not-run select=not-run");
  EXPECT_EQ(result.ExitCode(), 1);
  EXPECT_EQ(system.calls, (Calls{"register"}));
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
  EXPECT_EQ(system.calls, (Calls{"register", "list " + std::string(kId)}));
}

TEST(InputSourceRegistrationTest, DuplicateActsOnTheFirstAsBeforeAndFails) {
  FakeSystem system;
  system.sources = std::vector{Mode(), Titiq(false, true), Titiq(true, true)};
  const RegistrationResult result = RegisterInputSource(system);
  EXPECT_EQ(result.Line(),
            "register=ok id=ok listed=duplicate state=disabled selectable=yes enable=requested "
            "select=ok");
  EXPECT_EQ(result.ExitCode(), 1);
  EXPECT_EQ(system.calls, (Calls{"register", "list " + std::string(kId), "enable 0", "select 0"}));
}

}  // namespace
}  // namespace mozc::mac
