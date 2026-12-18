// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#import "mac/input_source_registration.h"

#import <Carbon/Carbon.h>
#import <Foundation/Foundation.h>

#include <cstddef>
#include <optional>
#include <string>
#include <vector>

namespace mozc::mac {

// The postinstall (postflight_titiq_oss_cleanup.sh) records this line only
// when it has these fields in this order; postflight_titiq_session_test.zsh
// compares the two. Change both together.
std::string RegistrationResult::Line() const {
  return "register=" + register_step + " id=" + id + " listed=" + listed +
         " state=" + state + " selectable=" + selectable + " enable=" + enable +
         " select=" + select;
}

int RegistrationResult::ExitCode() const {
  const bool registered = register_step == "ok" && id == "ok" && listed == "one";
  return registered && enable != "failed" ? 0 : 1;
}

RegistrationResult RegisterInputSource(InputSourceSystem &system) {
  RegistrationResult result;
  // Without a URL nothing can be registered, but an earlier registration may
  // still list the source: look it up as before.
  if (system.HasBundleURL()) {
    result.register_step = system.Register() ? "ok" : "failed";
  } else {
    result.register_step = "no-url";
  }

  const std::optional<std::string> bundle_id = system.BundleID();
  if (!bundle_id.has_value()) {
    result.id = "missing";
    return result;
  }
  result.id = "ok";

  const std::optional<std::vector<InputSourceSystem::Source>> sources = system.List(*bundle_id);
  if (!sources.has_value()) {
    result.listed = "unavailable";
    return result;
  }
  if (sources->empty()) {
    result.listed = "missing";
    return result;
  }
  // The earlier version acted on the first match of the full list, whose
  // order TIS keeps in a filtered one (measured on #282). Keep that, and
  // report a duplicate as a failure.
  result.listed = sources->size() == 1 ? "one" : "duplicate";

  const InputSourceSystem::Source &source = sources->front();
  result.selectable =
      !source.selectable.has_value() ? "unknown" : (*source.selectable ? "yes" : "no");
  if (!source.enabled.has_value()) {
    result.state = "unknown";
  } else if (*source.enabled) {
    result.state = "enabled";
    return result;
  } else {
    result.state = "disabled";
  }
  // An unknown flag is treated as not enabled, as before.
  result.enable = system.Enable(0) ? "requested" : "failed";
  result.select = system.Select(0) ? "ok" : "failed";
  return result;
}

namespace {

std::optional<bool> BooleanProperty(TISInputSourceRef source, CFStringRef key) {
  CFTypeRef value = TISGetInputSourceProperty(source, key);
  if (value == nullptr || CFGetTypeID(value) != CFBooleanGetTypeID()) {
    return std::nullopt;
  }
  return CFBooleanGetValue(static_cast<CFBooleanRef>(value));
}

class SystemInputSources : public InputSourceSystem {
 public:
  explicit SystemInputSources(NSBundle *bundle) : bundle_(bundle) {}

  bool HasBundleURL() const override { return bundle_.bundleURL != nil; }

  std::optional<std::string> BundleID() const override {
    NSString *bundle_id = bundle_.bundleIdentifier;
    if (bundle_id == nil) {
      return std::nullopt;
    }
    const char *utf8 = bundle_id.UTF8String;
    return utf8 == nullptr ? std::nullopt : std::optional<std::string>(utf8);
  }

  bool Register() override {
    return TISRegisterInputSource((__bridge CFURLRef)bundle_.bundleURL) == noErr;
  }

  std::optional<std::vector<Source>> List(const std::string &source_id) override {
    refs_ = nil;
    NSString *wanted = [NSString stringWithUTF8String:source_id.c_str()];
    if (wanted == nil) {
      return std::nullopt;
    }
    NSDictionary *filter = @{(__bridge NSString *)kTISPropertyInputSourceID : wanted};
    NSArray *list =
        CFBridgingRelease(TISCreateInputSourceList((__bridge CFDictionaryRef)filter, true));
    if (list == nil) {
      return std::nullopt;
    }
    refs_ = list;
    std::vector<Source> sources;
    for (id object in list) {
      TISInputSourceRef source = (__bridge TISInputSourceRef)object;
      sources.push_back({BooleanProperty(source, kTISPropertyInputSourceIsEnabled),
                         BooleanProperty(source, kTISPropertyInputSourceIsSelectCapable)});
    }
    return sources;
  }

  bool Enable(size_t index) override {
    return TISEnableInputSource((__bridge TISInputSourceRef)refs_[index]) == noErr;
  }

  bool Select(size_t index) override {
    return TISSelectInputSource((__bridge TISInputSourceRef)refs_[index]) == noErr;
  }

 private:
  NSBundle *bundle_;
  NSArray *refs_ = nil;
};

}  // namespace

RegistrationResult RegisterMainBundleInputSource() {
  SystemInputSources system([NSBundle mainBundle]);
  return RegisterInputSource(system);
}

}  // namespace mozc::mac
