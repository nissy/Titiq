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

#include "session/key_info_util.h"

#include <algorithm>
#include <istream>
#include <map>
#include <optional>
#include <set>
#include <sstream>
#include <string>
#include <vector>

#include "absl/log/log.h"
#include "absl/strings/str_split.h"
#include "absl/types/span.h"
#include "base/config_file_stream.h"
#include "composer/key_event_util.h"
#include "composer/key_parser.h"
#include "config/config_handler.h"
#include "config/keymap_table.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "session/keymap.h"

namespace mozc {
namespace {

using ::mozc::config::Config;

enum class ExtractKeyType {
  kDirectModeKey,
  kDirectModeImeOffKey,
  kActiveModeImeOnKey,
};

// Keep bindings by mode until overlays have replaced the primary table's keys.
// Direct IMEOff is also used by the Windows frontend while the IME is off.
class ModeKeys {
 public:
  explicit ModeKeys(ExtractKeyType type) : type_(type) {}

  void Read(std::istream& input) {
    config::KeymapTableReader reader(input);
    std::string line;
    while (reader.Read(line)) {
      const std::vector<std::string> fields =
          absl::StrSplit(line, '\t', absl::SkipEmpty());
      if (fields.size() != 3) {
        LOG(ERROR) << "Invalid format: " << line;
        continue;
      }
      const auto& mode = fields[0];
      const bool direct = mode == "Direct" || mode == "DirectInput";
      const bool want_direct = type_ != ExtractKeyType::kActiveModeImeOnKey;
      if (direct != want_direct) {
        continue;
      }
      commands::KeyEvent event;
      KeyInformation key;
      if (!KeyParser::ParseKey(fields[1], &event) ||
          !KeyEventUtil::GetKeyInformation(event, &key)) {
        continue;
      }
      auto& keys = by_mode_[direct ? "DirectInput" : mode];
      if (type_ == ExtractKeyType::kDirectModeKey) {
        keys.insert(key);
        continue;
      }
      const auto steps = keymap::KeyMapManager::ParseCommandSequence(fields[2]);
      const bool matches =
          steps.size() == 1 && steps.front() == (direct ? "IMEOff" : "IMEOn");
      if (!matches && !keys.contains(key)) continue;
#ifdef NDEBUG
      if (std::find(steps.begin(), steps.end(), "ReportBug") != steps.end()) {
        continue;
      }
#endif
      if (!validator_) validator_.emplace();
      if (!validator_->AddCommand(mode, fields[1], fields[2])) continue;
      if (matches) {
        keys.insert(key);
      } else {
        keys.erase(key);
      }
    }
  }

  void ReadFile(Config::SessionKeymap preset) {
    const char* filename = keymap::KeyMapManager::GetKeyMapFileName(preset);
    if (auto input = ConfigFileStream::LegacyOpen(filename)) {
      Read(*input);
    } else {
      LOG(ERROR) << "Could not open keymap: " << filename;
    }
  }

  std::vector<KeyInformation> Sorted() const {
    std::set<KeyInformation> result;
    for (const auto& [mode, keys] : by_mode_) {
      result.insert(keys.begin(), keys.end());
    }
    return {result.begin(), result.end()};
  }

 private:
  ExtractKeyType type_;
  std::map<std::string, std::set<KeyInformation>> by_mode_;
  std::optional<keymap::KeyMapManager> validator_;
};

std::vector<KeyInformation> ExtractSortedKeysFromConfig(
    const Config& config, ExtractKeyType type) {
  ModeKeys keys(type);
  if (config.session_keymap() == Config::CUSTOM &&
      !config.custom_keymap_table().empty()) {
    std::istringstream input(config.custom_keymap_table());
    keys.Read(input);
  } else {
    keys.ReadFile(config.session_keymap() == Config::CUSTOM
                      ? config::ConfigHandler::GetDefaultKeyMap()
                      : config.session_keymap());
  }
  for (int overlay : config.overlay_keymaps()) {
    keys.ReadFile(static_cast<Config::SessionKeymap>(overlay));
  }
  return keys.Sorted();
}

}  // namespace

std::vector<KeyInformation> KeyInfoUtil::ExtractSortedDirectModeKeys(
    const config::Config& config) {
  return ExtractSortedKeysFromConfig(config, ExtractKeyType::kDirectModeKey);
}

std::vector<KeyInformation> KeyInfoUtil::ExtractSortedDirectModeImeOffKeys(
    const config::Config& config) {
  return ExtractSortedKeysFromConfig(config,
                                     ExtractKeyType::kDirectModeImeOffKey);
}

std::vector<KeyInformation> KeyInfoUtil::ExtractSortedActiveModeImeOnKeys(
    const config::Config& config) {
  return ExtractSortedKeysFromConfig(config,
                                     ExtractKeyType::kActiveModeImeOnKey);
}

bool KeyInfoUtil::ContainsKey(absl::Span<const KeyInformation> sorted_keys,
                              const commands::KeyEvent& key_event) {
  for (const KeyInformation key_info :
       KeyEventUtil::GetKeyInformationLookupCandidates(key_event)) {
    if (std::binary_search(sorted_keys.begin(), sorted_keys.end(), key_info)) {
      return true;
    }
  }
  if (KeyEventUtil::IsNumpadKey(key_event)) {
    commands::KeyEvent normalized;
    KeyEventUtil::NormalizeNumpadKey(key_event, &normalized);
    return ContainsKey(sorted_keys, normalized);
  }
  return false;
}

bool KeyInfoUtil::ContainsKeyInformation(
    absl::Span<const KeyInformation> sorted_keys,
    KeyInformation key_info) {
  return std::binary_search(sorted_keys.begin(), sorted_keys.end(), key_info);
}

}  // namespace mozc
