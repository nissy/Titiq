// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_MAC_INPUT_SOURCE_REGISTRATION_H_
#define MOZC_MAC_INPUT_SOURCE_REGISTRATION_H_

#include <cstddef>
#include <optional>
#include <string>
#include <vector>

namespace mozc::mac {

// What the installed app's --register_input_source did, step by step (#277).
// The postinstall writes Line() to the installer log. Each field is a fixed
// word, so that a log can be read without guessing. Line() and the
// postinstall's check of it must name the same fields in the same order: see
// input_source_registration.mm.
struct RegistrationResult {
  // TISRegisterInputSource on the app bundle: ok, failed or no-url.
  std::string register_step = "not-run";
  // The bundle identifier: ok or missing (none, or not UTF-8).
  std::string id = "not-run";
  // How many input sources have the bundle identifier: one, missing,
  // duplicate or unavailable (no list was returned; TISCreateInputSourceList
  // also returns none when nothing matches, so this includes not installed).
  std::string listed = "not-run";
  // The enabled flag before any request: enabled, disabled or unknown.
  std::string state = "not-run";
  // The select-capable flag: yes, no or unknown.
  std::string selectable = "not-run";
  // TISEnableInputSource and TISSelectInputSource: requested/ok or failed.
  std::string enable = "not-run";
  std::string select = "not-run";

  std::string Line() const;
  // 1 when registration could not be requested for exactly one source.
  // A failed selection alone is not a failure: the source stays enabled.
  int ExitCode() const;
};

// The Text Input Sources calls that RegisterInputSource makes. Sources are
// addressed by their position in the last List().
class InputSourceSystem {
 public:
  struct Source {
    std::optional<bool> enabled;     // nullopt: no readable flag
    std::optional<bool> selectable;  // nullopt: no readable flag
  };
  virtual ~InputSourceSystem() = default;
  virtual bool HasBundleURL() const = 0;
  virtual std::optional<std::string> BundleID() const = 0;
  // true when TISRegisterInputSource returned noErr.
  virtual bool Register() = 0;
  // The installed sources whose identifier is id, enabled or not, as
  // TISCreateInputSourceList selects them, in its order; nullopt when it
  // returns no list.
  virtual std::optional<std::vector<Source>> List(const std::string &source_id) = 0;
  virtual bool Enable(size_t index) = 0;
  virtual bool Select(size_t index) = 0;
};

// Registers the bundle and, unless its source is enabled already, asks to
// enable and select it. The decisions are those of the earlier version; this
// only records each step. An enabled source is left alone, which avoids a
// permission prompt and keeps the user's input source on upgrades.
RegistrationResult RegisterInputSource(InputSourceSystem &system);

// The system's Text Input Sources for the running app's main bundle.
RegistrationResult RegisterMainBundleInputSource();

}  // namespace mozc::mac

#endif  // MOZC_MAC_INPUT_SOURCE_REGISTRATION_H_
