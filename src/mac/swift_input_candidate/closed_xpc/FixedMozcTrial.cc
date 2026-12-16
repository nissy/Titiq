// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "mac/swift_input_candidate/closed_xpc/FixedMozcTrial.h"

#include <dirent.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <memory>
#include <string>
#include <string_view>
#include <utility>

#include "base/system_util.h"
#include "config/config_handler.h"
#include "data_manager/oss/oss_data_manager.h"
#include "engine/engine.h"
#include "mac/swift_input_candidate/PreparedSessionEval.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "session/session_handler.h"

namespace mozc::mac_candidate {
namespace {

bool OwnDirectory(const struct stat& st) {
  return S_ISDIR(st.st_mode) && st.st_uid == geteuid() && (st.st_mode & 07777) == 0700;
}

bool SameNode(const struct stat& a, const struct stat& b) {
  return a.st_dev == b.st_dev && a.st_ino == b.st_ino;
}

// A dedicated runner must create this otherwise unused directory in its
// own isolated filesystem. No caller, environment or XPC path is accepted.
constexpr char kBase[] = "/private/tmp/titiq-fixed-xpc-runner";
constexpr char kProfile[] = "profile";

bool CurrentDirectory(int fd, const struct stat& own) {
  struct stat current{};
  return fd >= 0 && fstat(fd, &current) == 0 && OwnDirectory(current) && SameNode(current, own);
}

bool DirectoryEmpty(int fd) {
  const int copy = fcntl(fd, F_DUPFD_CLOEXEC, 0);
  if (copy < 0) return false;
  DIR* directory = fdopendir(copy);
  if (!directory) {
    close(copy);
    return false;
  }
  bool empty = true;
  for (;;) {
    errno = 0;
    const auto* entry = readdir(directory);
    if (!entry) {
      empty = errno == 0;
      break;
    }
    const std::string_view name(entry->d_name);
    if (name != "." && name != "..") {
      empty = false;
      break;
    }
  }
  return closedir(directory) == 0 && empty;
}

// Creation is relative to the physically opened runner directory. Mozc's
// later path API is not atomic against malicious same-UID name replacement.
class EmptyProfile {
 public:
  EmptyProfile() = default;
  EmptyProfile(const EmptyProfile&) = delete;
  EmptyProfile& operator=(const EmptyProfile&) = delete;
  ~EmptyProfile() {
    if (profile_ >= 0) close(profile_);
    if (base_ >= 0) close(base_);
    // Never unlink on this signed code path. Reclamation belongs to the
    // isolated runner, with its own verified/still-owned root.
  }

  bool Open() {
    struct stat tmp{};
    if (geteuid() == 0 || geteuid() != getuid() ||
        lstat("/private/tmp", &tmp) != 0 || !S_ISDIR(tmp.st_mode) ||
        tmp.st_uid != 0 || !(tmp.st_mode & S_ISVTX) ||
        lstat(kBase, &own_base_) != 0 || !OwnDirectory(own_base_)) return false;
    base_ = open(kBase, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (!CurrentBase() || !DirectoryEmpty(base_) || !CurrentBase() ||
        mkdirat(base_, kProfile, 0700) != 0 ||
        fstatat(base_, kProfile, &own_profile_, AT_SYMLINK_NOFOLLOW) != 0 ||
        !OwnDirectory(own_profile_)) return false;
    profile_ = openat(base_, kProfile, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    return Current() && DirectoryEmpty(profile_) && Current();
  }

  bool Current() const {
    struct stat entry{};
    return CurrentBase() && CurrentDirectory(profile_, own_profile_) &&
        fstatat(base_, kProfile, &entry, AT_SYMLINK_NOFOLLOW) == 0 &&
        OwnDirectory(entry) && SameNode(entry, own_profile_);
  }

  static std::string Path() { return std::string(kBase) + "/" + kProfile; }

 private:
  bool CurrentBase() const {
    struct stat entry{};
    return CurrentDirectory(base_, own_base_) && lstat(kBase, &entry) == 0 &&
        OwnDirectory(entry) && SameNode(entry, own_base_);
  }

  int base_ = -1;
  int profile_ = -1;
  struct stat own_base_{}, own_profile_{};
};

using commands::Command;
using commands::Input;
using commands::KeyEvent;
using commands::Output;

}  // namespace

struct FixedMozcTrial::State {
  EmptyProfile profile;
  std::unique_ptr<SessionHandler> handler;
  uint64_t id = 0;
  FixedStep next = FixedStep::kOpen;

  bool Open(const std::function<bool()>& live);
};

FixedMozcTrial::FixedMozcTrial() : state_(std::make_unique<State>()) {}
FixedMozcTrial::~FixedMozcTrial() = default;

bool FixedMozcTrial::State::Open(const std::function<bool()>& live) {
  if (!live() || !profile.Open() || !live()) return false;
  SystemUtil::SetUserProfileDirectory(profile.Path());  // Before any Config/Engine calls.
  auto allowed = [&] { return live() && profile.Current(); };
  if (!allowed() || SystemUtil::GetUserProfileDirectory() != profile.Path()) return false;

  auto options = config::ConfigHandler::GetCopiedConfig();
  options.set_session_keymap(config::Config::MACOS);
  options.set_incognito_mode(true);
  options.set_use_dictionary_suggest(false);
  options.set_use_history_suggest(false);
  options.set_use_live_conversion(false);
  options.set_use_zenz_live_correction(false);
  options.set_enable_external_dictionary(false);
  options.clear_external_dictionary_path();
  options.clear_external_dictionary_paths();
  options.clear_external_dictionary_source_options();
  if (!allowed() || !config::ConfigHandler::SetConfig(options) || !allowed()) return false;
  const auto effective = config::ConfigHandler::GetSharedConfig();
  if (!effective || effective->session_keymap() != config::Config::MACOS ||
      !effective->incognito_mode() || effective->use_dictionary_suggest() ||
      effective->use_history_suggest() || effective->use_live_conversion() ||
      effective->use_zenz_live_correction() || effective->enable_external_dictionary() ||
      !allowed()) return false;

  auto engine = Engine::CreateEngine(std::make_unique<const oss::OssDataManager>());
  if (!engine.ok() || !allowed()) return false;
  handler = std::make_unique<SessionHandler>(std::move(engine).value());
  return allowed();
}

bool FixedMozcTrial::Evaluate(FixedStep step, const std::function<bool()>& live,
                              Output& output) {
  State& state = *state_;
  output.Clear();
  if (state.next != step || !live()) return false;
  // Never evaluate the same step again, even if the given peer goes away.
  state.next = static_cast<FixedStep>(static_cast<uint64_t>(step) + 1);
  if (step == FixedStep::kOpen && !state.Open(live)) return false;
  auto evaluate = [&](Command& command) {
    return state.handler && live() && state.profile.Current() &&
        EvaluatePreparedRequest(*state.handler, state.id, command) == PreparedEvalResult::kReply &&
        live() && state.profile.Current();
  };
  Command command;
  auto* input = command.mutable_input();
  switch (step) {
    case FixedStep::kOpen: {
      Command create;
      create.mutable_input()->set_type(Input::CREATE_SESSION);
      if (!evaluate(create)) return false;
      state.id = create.output().id();
      if (!state.id) return false;
      input->set_type(Input::SEND_COMMAND);
      input->set_id(state.id);
      input->mutable_command()->set_type(commands::SessionCommand::TURN_ON_IME);
      input->mutable_command()->set_composition_mode(commands::HIRAGANA);
      break;
    }
    case FixedStep::kLetter:
      input->set_type(Input::SEND_KEY);
      input->set_id(state.id);
      input->mutable_key()->set_key_code('a');
      break;
    case FixedStep::kReturn:
      input->set_type(Input::SEND_KEY);
      input->set_id(state.id);
      input->mutable_key()->set_special_key(KeyEvent::ENTER);
      break;
    case FixedStep::kDelete:
      input->set_type(Input::DELETE_SESSION);
      input->set_id(state.id);
      break;
    default:
      return false;
  }
  if (!evaluate(command)) return false;
  output.Swap(command.mutable_output());
  return true;
}
}  // namespace mozc::mac_candidate
