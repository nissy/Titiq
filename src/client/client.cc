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

// A class handling the IPC connection for the session b/w server and clients.

#include "client/client.h"

#include <unistd.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <ios>
#include <memory>
#include <ostream>
#include <string>
#include <utility>
#include <vector>

#include "absl/log/check.h"
#include "absl/log/log.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/time/time.h"
#include "base/clock.h"
#include "base/const.h"
#include "base/file_stream.h"
#include "base/file_util.h"
#include "base/process.h"
#include "base/system_util.h"
#include "base/util.h"
#include "base/version.h"
#include "base/vlog.h"
#include "client/character_renderability.h"
#include "client/client_interface.h"
#include "client/start_record.h"
#include "config/config_handler.h"
#include "ipc/ipc.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "protocol/dictionary_cost_limits.h"
#include "protocol/input_privacy.h"
#include "session/key_info_util.h"

#ifdef __APPLE__
#include "base/mac/mac_process.h"
#endif  // __APPLE__

namespace mozc {
namespace client {

namespace {
constexpr char kServerAddress[] = "session";  // name for the IPC connection.
constexpr int kResultBufferSize = 8192 * 32;  // size of IPC buffer
constexpr size_t kMaxPlayBackSize = 512;      // size of maximum history

#ifdef DEBUG
constexpr absl::Duration kDefaultTimeout =
    absl::Seconds(100);  // 100 sec for dbg
#else                    // DEBUG
constexpr absl::Duration kDefaultTimeout = absl::Seconds(30);  // 30 sec for opt
#endif                   // DEBUG

// Delete Session is called inside the Destructor of Client class.
// To prevent from an application being stalled at the close time,
// we change the timeout of DeleteSession shorter.
// This timeout is only applied in the DeleteSessions command
// called from Destructor. When an application calls DeleteSession
// explicitly, the default timeout is used.
constexpr absl::Duration kDeleteSessionOnDestructorTimeout = absl::Seconds(1);

// Undo and a live conversion can show the same edit with different
// annotations. Require the same text, reading, segment boundaries and caret.
bool SamePreedit(const commands::Preedit& expected,
                 const commands::Preedit& actual) {
  if (expected.cursor() != actual.cursor() ||
      expected.segment_size() != actual.segment_size()) {
    return false;
  }
  for (int i = 0; i < expected.segment_size(); ++i) {
    const auto& a = expected.segment(i);
    const auto& b = actual.segment(i);
    if (a.key() != b.key() || a.value() != b.value() ||
        a.is_pending_roman() != b.is_pending_roman()) {
      return false;
    }
  }
  return true;
}

bool IsPrivate(const commands::Input& input) {
  // The Mac's focus-loss SUBMIT is also treated as private by the session.
  return input.context().is_private_input() ||
         input.context().input_field_type() == commands::Context::PASSWORD ||
         input.config().incognito_mode() ||
         input.command().type() == commands::SessionCommand::SUBMIT;
}

// Protection began after |input| was written as ordinary input. Returns false
// if it must not be sent: a reconversion carries the selected text, and the
// read-only probe asks for text. A reset carries no text at all.
bool ProtectInput(commands::Input* input) {
  if (input->type() == commands::Input::TEST_SEND_KEY ||
      input->command().type() == commands::SessionCommand::CONVERT_REVERSE) {
    return false;
  }
  if (input->command().type() != commands::SessionCommand::RESET_CONTEXT) {
    commands::Context* context = input->mutable_context();
    context->clear_preceding_text();
    context->clear_zenz_preceding_text();
    context->set_input_field_type(commands::Context::PASSWORD);
  }
  return true;
}

// What a replay sends once the field is protected. Returns false for what was
// typed before that: only the mode goes out, without the text around it.
bool ProtectReplay(commands::Input* input) {
  if (IsPrivate(*input)) return true;
  if (input->command().type() !=
      commands::SessionCommand::SWITCH_COMPOSITION_MODE) {
    return false;
  }
  const commands::Context& context = input->context();
  if (!context.preceding_text().empty()) {
    input->mutable_context()->clear_preceding_text();
  }
  if (!context.zenz_preceding_text().empty()) {
    input->mutable_context()->clear_zenz_preceding_text();
  }
  return true;
}

// The replay buffer can contain keystrokes, surrounding text and settings.
// Keep the diagnostic writer independent of the actual requests and responses.
void RecordSessionRetry(commands::Input::CommandType type,
                        size_t history_count) {
  const std::string path = FileUtil::JoinPath(
      SystemUtil::GetUserProfileDirectory(), "query_of_death.log");
  OutputFileStream output(path, std::ios::app);
  output << "---- Session retry ----\n"
         << "Version: " << Version::GetMozcVersion() << '\n'
         << "History count: " << history_count << '\n'
         << "Command type: " << commands::Input::CommandType_Name(type) << '\n'
         << "---- End session retry ----\n";
}
}  // namespace

Client::Client()
    : id_(0),
      server_launcher_(std::make_unique<ServerLauncher>()),
      timeout_(kDefaultTimeout),
      server_status_(SERVER_UNKNOWN),
      server_protocol_version_(0),
      server_process_id_(0),
      mode_after_composition_(commands::DIRECT) {
  response_.reserve(kResultBufferSize);
  client_factory_ = IPCClientFactory::GetIPCClientFactory();

  // Initialize direct_mode_keys_
  direct_mode_keys_ = KeyInfoUtil::ExtractSortedDirectModeKeys(
      *config::ConfigHandler::GetSharedConfig());

  InitDefaultRequest();

#ifdef MOZC_USE_SVS_JAPANESE
  InitRequestForSvsJapanese(true);
#endif  // MOZC_USE_SVS_JAPANESE
}

Client::~Client() {
  patience_.reset();
  set_timeout(kDeleteSessionOnDestructorTimeout);
  DeleteSession();
}

void Client::InitDefaultRequest() {
  if (!request_) {
    request_ = std::make_unique<commands::Request>();
  }
  request_->clear_additional_renderable_character_groups();
  for (const commands::Request::AdditionalRenderableCharacterGroup group :
       CharacterRenderability::GetSupportedGroups()) {
    request_->add_additional_renderable_character_groups(group);
  }
}

void Client::InitRequestForSvsJapanese(bool use_svs) {
  if (!request_) {
    InitDefaultRequest();
  }

  uint32_t variation_types =
      request_->decoder_experiment_params().variation_character_types();
  if (use_svs) {
    variation_types |= commands::DecoderExperimentParams::SVS_JAPANESE;
  } else {
    variation_types &= ~commands::DecoderExperimentParams::SVS_JAPANESE;
  }
  request_->mutable_decoder_experiment_params()->set_variation_character_types(
      variation_types);
}

bool Client::EnsureConnection() {
  if (patience_) return ConnectWithin();
  switch (server_status_) {
    case SERVER_OK:
    case SERVER_INVALID_SESSION:
      return true;
      break;
    case SERVER_FATAL:
      // once the current status goes into SERVER_FATAL. do nothing.
      return false;
      break;
    case SERVER_TIMEOUT:
      OnFatal(ServerLauncherInterface::SERVER_TIMEOUT);
      server_status_ = SERVER_FATAL;
      return false;
      break;
    case SERVER_BROKEN_MESSAGE:
      OnFatal(ServerLauncherInterface::SERVER_BROKEN_MESSAGE);
      server_status_ = SERVER_FATAL;
      return false;
      break;
    case SERVER_VERSION_MISMATCH:
      OnFatal(ServerLauncherInterface::SERVER_VERSION_MISMATCH);
      server_status_ = SERVER_FATAL;
      return false;
      break;
    case SERVER_SHUTDOWN:
#ifdef DEBUG
      OnFatal(ServerLauncherInterface::SERVER_SHUTDOWN);
#endif  // DEBUG
      // don't break here as SERVER_SHUTDOWN and SERVER_UNKNOWN
      // have basically the same treatment.
      [[fallthrough]];
    case SERVER_UNKNOWN:
      if (StartServer()) {
        server_status_ = SERVER_INVALID_SESSION;
        return true;
      } else {
        LOG(ERROR) << "Cannot start server";
        OnFatal(ServerLauncherInterface::SERVER_FATAL);
        server_status_ = SERVER_FATAL;
        return false;
      }
      break;
    default:
      LOG(ERROR) << "Unknown status: " << server_status_;
      break;
  }

  return true;
}

bool Client::ConnectWithin() {
  switch (server_status_) {
    case SERVER_FATAL:
      return false;
    case SERVER_BROKEN_MESSAGE:
    case SERVER_VERSION_MISMATCH:
      if (StartRecord::Get().TakePermanentReport()) {
        OnFatal(server_status_ == SERVER_BROKEN_MESSAGE
                    ? ServerLauncherInterface::SERVER_BROKEN_MESSAGE
                    : ServerLauncherInterface::SERVER_VERSION_MISMATCH);
      }
      server_status_ = SERVER_FATAL;
      return false;
    case SERVER_OK:
    case SERVER_INVALID_SESSION:
      if (!StartRecord::Get().MustLook(*patience_)) return true;
      break;
    case SERVER_UNKNOWN:
    case SERVER_SHUTDOWN:
    case SERVER_TIMEOUT:
      break;
  }
  if (server_launcher_ == nullptr) return false;
  const std::function<bool()> is_protected = [this] { return IsProtected(); };
  const bool connected = StartRecord::Get().Connect(
      {*server_launcher_, *this, *patience_, is_protected});
  if (!connected) {
    ReportFailure();
    return false;
  }
  if (server_status_ != SERVER_OK) server_status_ = SERVER_INVALID_SESSION;
  return true;
}

bool Client::MayAnswerLater() const {
  // A status past this one is permanent.
  return server_launcher_ != nullptr && server_status_ <= SERVER_TIMEOUT &&
         StartRecord::Get().MayComeLater();
}

void Client::HeldEditShown() { StartRecord::Get().AnsweredKey(); }

void Client::ReportFailure() {
  if (patience_->answer != Patience::kWait || !patience_->typed ||
      IsProtected()) {
    return;
  }
  StartRecord& record = StartRecord::Get();
  if (!record.TakeReport()) return;
  OnFatal(record.IsStuck() ? ServerLauncherInterface::SERVER_TIMEOUT
                           : ServerLauncherInterface::SERVER_FATAL);
}

bool Client::EnsureSession() {
  if (!EnsureConnection()) {
    return false;
  }

  if (server_status_ == SERVER_OK) {
    return true;
  }
  DCHECK_EQ(server_status_, SERVER_INVALID_SESSION);

  if (patience_ && !patience_->new_session) {
    return false;
  }

  if (!CreateSession()) {
    LOG(ERROR) << "CreateSession failed";
    // call EnsureConnection to display error message
    if (!patience_ || server_status_ == SERVER_VERSION_MISMATCH ||
        server_status_ == SERVER_BROKEN_MESSAGE) {
      EnsureConnection();
    }
    return false;
  }

  // Call SET_REQUEST if request_ is not nullptr.
  if (request_) {
    commands::Input input;
    input.set_id(id_);
    input.set_type(commands::Input::SET_REQUEST);
    *input.mutable_request() = *request_;
    commands::Output output;
    if (!CallAndCheckVersion(input, &output) || output.id() != id_ ||
        output.error_code() != commands::Output::SESSION_SUCCESS) {
      return false;
    }
  }

  restore_host_privacy_ = host_private_input_;
  server_status_ = SERVER_OK;
  return true;
}

bool Client::PlaybackHistory(bool* withheld) {
  if (history_inputs_.size() >= kMaxPlayBackSize) {
    return false;
  }

  commands::Output output;
  MOZC_VLOG(1) << "Playback history: size=" << history_inputs_.size();
  for (size_t i = 0; i < history_inputs_.size(); ++i) {
    auto& input = history_inputs_[i];
    // Protection can begin while the converter starts, or between two of these.
    if (IsProtected() && !ProtectReplay(&input)) {
      *withheld = expected_preedit_.segment_size() != 0;
      if (*withheld) return false;
      continue;
    }
    input.set_id(id_);
    if (!CallAndCheckVersion(input, &output) || output.id() != id_ ||
        output.error_code() != commands::Output::SESSION_SUCCESS ||
        (input.has_expected_replay_settings() &&
         (!output.has_replay_settings() ||
          output.replay_settings() != input.expected_replay_settings())) ||
        output.has_result() || output.has_deletion_range()) {
      LOG(ERROR) << "Playback failed at " << i + 1 << " of "
                 << history_inputs_.size() << ", command type: "
                 << commands::Input::CommandType_Name(input.type());
      return false;
    }
  }
  // Some private declarations arrive on rejected/non-replayable operations.
  // Matching text alone cannot prove this is still the same protected edit.
  if (expected_preedit_.segment_size() != 0 && history_private_ &&
      !output.private_input()) {
    return false;
  }
  return SamePreedit(expected_preedit_, output.preedit());
}

void Client::DiscardSession() {
  ResetHistory();
  if (server_status_ == SERVER_OK) {
    DeleteSession();
    server_status_ = SERVER_INVALID_SESSION;
  }
}

bool Client::RestoreFailed(commands::Output* output) {
  // A partial replay must never own the application's marked text. Start
  // the next edit in a fresh session and let the application guard its mark.
  const bool marked = expected_preedit_.segment_size() > 0;
  DiscardSession();
  output->Clear();
  output->set_error_code(marked ? commands::Output::RESTORE_FAILED
                                : commands::Output::SESSION_FAILURE);
  return false;
}

bool Client::FailWithin(const commands::Input& input, Failed failed,
                        commands::Output* output) {
  if (server_status_ != SERVER_OK) ReportFailure();
  // The server answered, and what it has is not this edit.
  if (failed == Failed::kDiffers || server_status_ == SERVER_FATAL) {
    return RestoreFailed(output);
  }
  const bool answered = server_status_ == SERVER_OK && !out_of_time_ &&
                        failed == Failed::kSending;
  // Half of an edit was restored. The next request starts again.
  if (failed == Failed::kRestoring && server_status_ == SERVER_OK) {
    server_status_ = SERVER_INVALID_SESSION;
  }
  if (input.command().type() == commands::SessionCommand::RESET_CONTEXT &&
      !answered) {
    // There is nothing to reset in a session that will not be used again.
    if (server_status_ == SERVER_OK) server_status_ = SERVER_INVALID_SESSION;
    return AcceptReset(output);
  }
  if (patience_->answer == Patience::kLeave) {
    // The server reads what arrived in order. A switch that it reads late
    // still leaves the session as the next switch or key expects it.
    if (failed == Failed::kSending && server_status_ == SERVER_TIMEOUT &&
        IsModeSwitch(input)) {
      server_status_ = SERVER_OK;
    }
    output->Clear();
    output->set_error_code(commands::Output::SESSION_FAILURE);
    return false;
  }
  if (!answered && server_status_ == SERVER_OK) {
    server_status_ = SERVER_INVALID_SESSION;
  }
  return RestoreFailed(output);
}

bool Client::IsModeSwitch(const commands::Input& input) const {
  using C = commands::SessionCommand;
  if (input.command().type() == C::SWITCH_COMPOSITION_MODE) return true;
  // With an edit, these two also commit it.
  return expected_preedit_.segment_size() == 0 &&
         (input.command().type() == C::TURN_OFF_IME ||
          input.key().special_key() == commands::KeyEvent::ON ||
          input.key().special_key() == commands::KeyEvent::OFF);
}

bool Client::AcceptReset(commands::Output* output) {
  output->Clear();
  output->set_id(id_);
  output->set_error_code(commands::Output::SESSION_SUCCESS);
  return true;
}

void Client::PushHistory(const commands::Input &input,
                         const commands::Output &output) {
  using C = commands::SessionCommand;
  const auto& command = input.command();
  if (input.type() == commands::Input::TEST_SEND_KEY ||
      command.type() == C::GET_STATUS || command.type() == C::PREPARE_UNDO) {
    return;
  }
  const bool private_input = output.private_input() || IsPrivate(input) ||
                             (request_ && request_->is_incognito_mode());
  if (output.has_result()) private_preceding_context_ = private_input;
  if (!output.consumed()) {
    // Password cancellation and moving past a composition boundary can
    // commit the text while passing the key through to the application.
    if (output.has_result()) {
      ResetHistory();
    } else if (expected_preedit_.segment_size() != 0) {
      history_private_ |= private_input;
    }
    return;
  }

  if (output.has_mode()) {
    mode_after_composition_ = ModeAfterComposition(output);
  }

  if (command.type() == C::UNDO && command.has_undo_id()) {
    // A fresh session has no undo stack. Recreate the edit that preceded
    // this commit instead. A rejected or duplicate Undo changes nothing.
    if (output.has_deletion_range() && output.has_preedit()) {
      if (undo_history_ && undo_history_->id == command.undo_id()) {
        history_inputs_ = std::move(undo_history_->inputs);
        undo_history_.reset();
        AddUndoneEditToHistory(output);
      } else {
        ResetHistory();
      }
      history_private_ = private_input;
      expected_preedit_ = output.preedit();
    }
    return;
  }

  if (output.has_result()) {
    // Both keys and commands can commit text. Never replay the commit.
    const bool keep = output.result().has_undo_id() && !private_input &&
                      !history_private_;
    auto previous = std::move(history_inputs_);
    ResetHistory();
    if (keep) {
      undo_history_ = UndoHistory{output.result().undo_id(), std::move(previous)};
    }
    // This is the server's remaining edit, not an acknowledgement that
    // the application displayed it. The Mac checks its own destination.
    expected_preedit_ = output.preedit();
    if (!output.replay_key_after_commit() || !output.has_preedit() ||
        input.type() != commands::Input::SEND_KEY) {
      return;
    }
  } else {
    if (command.type() != C::SWITCH_COMPOSITION_MODE) {
      expected_preedit_ = output.preedit();
    }
    if (output.has_preedit()) {
      undo_history_.reset();
    }
  }

  history_private_ |= private_input;
  // Persistent actions have already taken effect. The new session will
  // consult that state itself when it recreates the conversion.
  if (output.has_config() || command.type() == C::PIN_CANDIDATE ||
      command.type() == C::UNPIN_CANDIDATE ||
      command.type() == C::DELETE_CANDIDATE_FROM_HISTORY) {
    return;
  }
  if (history_inputs_.size() < kMaxPlayBackSize) {
    history_inputs_.push_back(input);
    if (output.has_replay_settings()) {
      history_inputs_.back().set_expected_replay_settings(
          output.replay_settings());
    }
  }
}

void Client::AddUndoneEditToHistory(const commands::Output& undone) {
  if (history_inputs_.empty()) return;
  // A step of its own, not a mark on the last input: that input can be a
  // callback, which a new session rejects as stale without reading a mark.
  commands::Input restore;
  restore.set_type(commands::Input::SEND_COMMAND);
  restore.mutable_command()->set_type(
      commands::SessionCommand::RESTORE_UNDONE_EDIT);
  if (undone.undo_restored_reading()) {
    std::string* reading = restore.mutable_command()->mutable_restore_reading();
    for (const auto& segment : undone.preedit().segment()) {
      reading->append(segment.value());
    }
  }
  const commands::Input& last = history_inputs_.back();
  if (last.has_expected_replay_settings()) {
    restore.set_expected_replay_settings(last.expected_replay_settings());
  }
  history_inputs_.push_back(std::move(restore));
}

void Client::ResetHistory() {
  history_inputs_.clear();
  history_private_ = false;
  undo_history_.reset();
  expected_preedit_.Clear();
#if defined(__APPLE__)
  // Restore the Mac's input mode explicitly. A synthetic ON key would run
  // through a possibly different keymap before the first recorded edit.
  if (mode_after_composition_ != commands::DIRECT) {
    commands::Input input;
    input.set_type(commands::Input::SEND_COMMAND);
    input.mutable_command()->set_type(commands::SessionCommand::TURN_ON_IME);
    input.mutable_command()->set_composition_mode(mode_after_composition_);
    history_inputs_.push_back(std::move(input));
  }
#endif  // __APPLE__
}

void Client::GetHistoryInputs(std::vector<commands::Input> *result) const {
  result->clear();
  for (size_t i = 0; i < history_inputs_.size(); ++i) {
    result->push_back(history_inputs_[i]);
  }
}

bool Client::SendKeyWithContext(const commands::KeyEvent &key,
                                const commands::Context &context,
                                commands::Output *output) {
  commands::Input input;
  input.set_type(commands::Input::SEND_KEY);
  *input.mutable_key() = key;
  // If the pointer of |context| is not the default_instance, update the data.
  if (&context != &commands::Context::default_instance()) {
    *input.mutable_context() = context;
  }
  return EnsureCallCommand(&input, output);
}

bool Client::TestSendKeyWithContext(const commands::KeyEvent &key,
                                    const commands::Context &context,
                                    commands::Output *output) {
  commands::Input input;
  input.set_type(commands::Input::TEST_SEND_KEY);
  // If the pointer of |context| is not the default_instance, update the data.
  if (&context != &commands::Context::default_instance()) {
    *input.mutable_context() = context;
  }
  *input.mutable_key() = key;
  return EnsureCallCommand(&input, output);
}

bool Client::SendCommandWithContext(const commands::SessionCommand &command,
                                    const commands::Context &context,
                                    commands::Output *output) {
  commands::Input input;
  input.set_type(commands::Input::SEND_COMMAND);
  *input.mutable_command() = command;
  // If the pointer of |context| is not the default_instance, update the data.
  if (&context != &commands::Context::default_instance()) {
    *input.mutable_context() = context;
  }
  return EnsureCallCommand(&input, output);
}

bool Client::CheckVersionOrRestartServer() {
  commands::Input input;
  commands::Output output;
  input.set_type(commands::Input::NO_OPERATION);
  if (!CheckVersionOrRestartServerInternal(input, &output)) {
    LOG(ERROR) << "CheckVersionOrRestartServerInternal failed";
    if (!EnsureConnection()) {
      LOG(ERROR) << "EnsureConnection failed";
      return false;
    }
  }

  return true;
}

// A new session must reproduce the edit before processing the next key,
// whether we reconnected here or lost the old session on the first send.
bool Client::PrepareSession(Failed* failed) {
  *failed = Failed::kConnecting;
  if (server_status_ == SERVER_OK) return !patience_ || EnsureConnection();
  if (!EnsureSession()) return false;
  *failed = Failed::kRestoring;
  bool withheld = false;
  if (PlaybackHistory(&withheld)) return true;
  if (withheld) {
    // What was restored so far is not the edit.
    server_status_ = SERVER_INVALID_SESSION;
    *failed = Failed::kWithheld;
    return false;
  }
  if (server_status_ == SERVER_OK && !out_of_time_) {
    *failed = Failed::kDiffers;
  }
  return false;
}

bool Client::PrepareFirst(Failed* failed) {
  if (PrepareSession(failed)) return true;
  // The server can end while it is being prepared, not only after that.
  return patience_ && *failed == Failed::kConnecting && !out_of_time_ &&
         server_status_ == SERVER_SHUTDOWN && PrepareSession(failed);
}

bool Client::ProtectMidway(commands::Input* input, bool cut_history_link) {
  if (!ProtectInput(input)) return false;
  if (cut_history_link && input->has_context()) {
    commands::BreakPrivateHistoryLink(*input->mutable_context());
  }
  return true;
}

bool Client::SendPrepared(commands::Input* input, bool declaration,
                          commands::Output* output) {
  // A commit has no replay input. Supply the actual host restriction even
  // in that case; never infer one from a private server response.
  if (restore_host_privacy_ && host_private_input_ &&
      (!declaration || !input->context().has_is_private_input()) &&
      input->type() != commands::Input::TEST_SEND_KEY) {
    input->mutable_context()->set_is_private_input(true);
  }
  InitInput(input);
  if (!CallAndCheckVersion(*input, output)) {
    return false;
  }
  if (output->id() != id_) {
    server_status_ = SERVER_INVALID_SESSION;
    return false;
  }
  if (output->error_code() != commands::Output::SESSION_SUCCESS) return false;
  if (patience_ && patience_->typed &&
      input->type() == commands::Input::SEND_KEY) {
    StartRecord::Get().AnsweredKey();
  }
  return true;
}

bool Client::EnsureCallCommand(commands::Input *input,
                               commands::Output *output) {
  // A request that was protected from the start stays as its caller wrote it.
  const bool began_protected = IsProtected();
  bool withheld = false;
  out_of_time_ = false;
  // The old edit stops belonging to the client when it requests a reset.
  // A reconnect during this call must restore only the input mode.
  const bool reset =
      input->command().type() == commands::SessionCommand::RESET_CONTEXT;
  if (reset) {
    ResetHistory();
  }
  const bool declaration = input->type() != commands::Input::TEST_SEND_KEY &&
                           commands::CanDeclarePrivateInput(*input);
  if (declaration && input->context().has_is_private_input()) {
    host_private_input_ = input->context().is_private_input();
  }
  const bool cut_history_link = private_preceding_context_ && declaration &&
                                expected_preedit_.segment_size() == 0;
  if (cut_history_link && input->has_context()) {
    commands::BreakPrivateHistoryLink(*input->mutable_context());
  }
  if (patience_ && reset && server_status_ != SERVER_OK &&
      server_status_ <= SERVER_TIMEOUT) {
    return AcceptReset(output);
  }
  Failed failed = Failed::kConnecting;
  const auto send = [&] {
    failed = Failed::kSending;
    if (!began_protected && IsProtected() &&
        !ProtectMidway(input, cut_history_link)) {
      withheld = true;
      return false;
    }
    return SendPrepared(input, declaration, output);
  };
  // Nothing was sent, so the edit and its session are still the same.
  const auto withhold = [&] {
    output->Clear();
    output->set_error_code(commands::Output::SESSION_FAILURE);
    return false;
  };
  const auto fail = [&] {
    if (failed == Failed::kWithheld) {
      return ProtectInput(input) ? RestoreFailed(output) : withhold();
    }
    return patience_ ? FailWithin(*input, failed, output)
                     : RestoreFailed(output);
  };
  if (!PrepareFirst(&failed)) return fail();
  if (!send()) {
    if (withheld) return withhold();
    if (server_status_ != SERVER_SHUTDOWN &&
        server_status_ != SERVER_INVALID_SESSION) {
      return fail();
    }
#ifdef DEBUG
    RecordSessionRetry(input->type(), history_inputs_.size());
#endif  // DEBUG
    if (!PrepareSession(&failed) || !send()) {
      if (withheld) return withhold();
#ifndef DEBUG
      RecordSessionRetry(input->type(), history_inputs_.size());
#endif  // DEBUG
      return fail();
    }
  }

  if (declaration) restore_host_privacy_ = false;
  if (cut_history_link && output->consumed() && output->has_preedit() &&
      !output->has_result()) {
    private_preceding_context_ = false;
  }
  if (!reset) {
    PushHistory(*input, *output);
  }
  return true;
}

void Client::EnableCascadingWindow(const bool enable) {
  if (preferences_ == nullptr) {
    preferences_ = std::make_unique<config::Config>();
  }
  preferences_->set_use_cascading_window(enable);
}

void Client::set_timeout(absl::Duration timeout) { timeout_ = timeout; }

void Client::set_suppress_error_dialog(bool suppress) {
  server_launcher_->set_suppress_error_dialog(suppress);
}

void Client::set_client_capability(const commands::Capability &capability) {
  // Capabilities are sent only on CREATE_SESSION. A controller reused by
  // a different kind of client must not keep editing under the old policy.
  const bool changed =
      client_capability_.text_deletion() != capability.text_deletion() ||
      client_capability_.suppress_live_conversion() !=
          capability.suppress_live_conversion();
  client_capability_ = capability;
  if (changed && id_ != 0) {
    DiscardSession();
  }
}

void Client::NotifyInputOwnerChanged() {
  private_preceding_context_ = false;
  if (!host_private_input_) return;
  host_private_input_ = false;
  restore_host_privacy_ = false;
  // The old Session also remembers the declaration. Retire it without
  // submitting any old editing or synthesizing a new host declaration.
  DiscardSession();
}

bool Client::CreateSession() {
  id_ = 0;
  commands::Input input;
  input.set_type(commands::Input::CREATE_SESSION);

  *input.mutable_capability() = client_capability_;

  commands::ApplicationInfo *info = input.mutable_application_info();
  DCHECK(info);

  info->set_process_id(static_cast<uint32_t>(getpid()));
  info->set_thread_id(0);

  commands::Output output;
  if (!CheckVersionOrRestartServerInternal(input, &output)) {
    LOG(ERROR) << "CheckVersionOrRestartServer() failed";
    return false;
  }

  if (output.error_code() != commands::Output::SESSION_SUCCESS) {
    LOG(ERROR) << "Server returns an error";
    server_status_ = SERVER_INVALID_SESSION;
    return false;
  }

  id_ = output.id();
  return true;
}

bool Client::DeleteSession() {
  // No need to delete session
  if (id_ == 0) {
    return true;
  }

  commands::Input input;
  InitInput(&input);
  input.set_type(commands::Input::DELETE_SESSION);

  commands::Output output;
  if (!Call(input, &output)) {
    LOG(ERROR) << "DeleteSession failed";
    return false;
  }
  id_ = 0;
  return true;
}

bool Client::IsDirectModeCommand(const commands::KeyEvent &key) const {
  return KeyInfoUtil::ContainsKey(direct_mode_keys_, key);
}

bool Client::GetConfig(config::Config *config) {
  commands::Input input;
  InitInput(&input);
  input.set_type(commands::Input::GET_CONFIG);

  // Another field's client may have found that it does not answer.
  if (patience_ && StartRecord::Get().MustLook(*patience_) &&
      !ConnectWithin()) {
    return false;
  }

  commands::Output output;
  if (!Call(input, &output)) {
    // One of an old version never answers. What may have it replaced does so
    // here, as the first session does. Where nothing was sent, for a status
    // that is permanent or not yet told, the version is still that of an older
    // call.
    if (!patience_ || patience_->answer == Patience::kLeave ||
        !patience_->replaces || server_status_ >= SERVER_TIMEOUT ||
        server_protocol_version_ == IPC_PROTOCOL_VERSION ||
        !CheckVersionOrRestartServerInternal(input, &output)) {
      return false;
    }
  }

  if (!output.has_config()) {
    // The server cannot be the one that has our session.
    if (patience_ && server_status_ == SERVER_OK) {
      server_status_ = SERVER_INVALID_SESSION;
    }
    return false;
  }

  config->Clear();
  *config = output.config();
  return true;
}

bool Client::LookupDictionaryCostEntries(
    absl::string_view reading, uint32_t max_entries_per_source,
    commands::DictionaryCostLookupResult* result) {
  if (result == nullptr) {
    return false;
  }
  // Even a failed request must not leave stale entries visible in the GUI.
  result->Clear();
  if (reading.empty() ||
      reading.size() > commands::kDictionaryCostMaxReadingBytes ||
      !Util::IsValidUtf8(reading) || max_entries_per_source == 0) {
    return false;
  }
  commands::Input input;
  InitInput(&input);
  input.set_type(commands::Input::LOOKUP_DICTIONARY_COST_ENTRIES);
  auto* request = input.mutable_dictionary_cost_lookup_request();
  request->set_reading(std::string(reading));
  request->set_max_entries_per_source(max_entries_per_source);

  commands::Output output;
  if (!Call(input, &output) ||
      output.error_code() != commands::Output::SESSION_SUCCESS ||
      !output.has_dictionary_cost_lookup_result()) {
    return false;
  }
  const auto& incoming = output.dictionary_cost_lookup_result();
  if (incoming.entries_size() >
          2 * commands::kDictionaryCostMaxEntriesPerSource ||
      incoming.ByteSizeLong() > commands::kDictionaryCostMaxResponseBytes) {
    return false;
  }
  *result = incoming;
  return true;
}

bool Client::SetConfig(const config::Config &config) {
  commands::Input input;
  InitInput(&input);
  input.set_type(commands::Input::SET_CONFIG);
  *input.mutable_config() = config;

  commands::Output output;
  if (!Call(input, &output) ||
      output.error_code() != commands::Output::SESSION_SUCCESS) {
    return false;
  }

  // Legacy servers may omit the acknowledgement or the returned config.
  // A new server returns the actual runtime config even on persistence failure.
  direct_mode_keys_ = KeyInfoUtil::ExtractSortedDirectModeKeys(
      output.has_config() ? output.config() : config);
  return !output.has_config_update_result() ||
         output.config_update_result() == commands::Output::CONFIG_UPDATE_SUCCESS;
}

commands::Output::ConfigUpdateResult Client::CompareAndSetConfig(
    const config::Config& expected, const config::Config& config,
    config::Config* committed) {
  return CompareAndSetConfig(expected, config, committed, false, false);
}

commands::Output::ConfigUpdateResult Client::CompareAndSetConfig(
    const config::Config& expected, const config::Config& config,
    config::Config* committed, bool migrate_history, bool recover_config) {
  if (committed == nullptr || (migrate_history && recover_config)) {
    return commands::Output::CONFIG_UPDATE_FAILED;
  }
  commands::Input input;
  InitInput(&input);
  // Send exactly once. Even a lost response can mean the write committed.
  input.set_type(migrate_history ? commands::Input::MIGRATE_HISTORY_CONFIG
                 : recover_config ? commands::Input::RECOVER_CONFIG
                                  : commands::Input::COMPARE_AND_SET_CONFIG);
  *input.mutable_expected_config() = expected;
  *input.mutable_config() = config;

  commands::Output output;
  if (!Call(input, &output) ||
      output.error_code() != commands::Output::SESSION_SUCCESS ||
      !output.has_config_update_result()) {
    return commands::Output::CONFIG_UPDATE_UNKNOWN;
  }
  if (output.config_update_result() == commands::Output::CONFIG_UPDATE_SUCCESS) {
    if (!output.has_config()) {
      return commands::Output::CONFIG_UPDATE_UNKNOWN;
    }
    *committed = output.config();
    direct_mode_keys_ = KeyInfoUtil::ExtractSortedDirectModeKeys(*committed);
  }
  return output.config_update_result();
}

Client::ClearResult Client::ClearUserHistory() {
  return Clear(commands::Input::CLEAR_USER_HISTORY);
}

Client::ClearResult Client::ClearUserPrediction() {
  return Clear(commands::Input::CLEAR_USER_PREDICTION);
}

Client::ClearResult Client::ClearUnusedUserPrediction() {
  return Clear(commands::Input::CLEAR_UNUSED_USER_PREDICTION);
}

Client::ClearResult Client::Clear(commands::Input::CommandType type) {
  commands::Input input;
  InitInput(&input);
  input.set_type(type);
  commands::Output output;
  // The server fills the ID of every answer. Without one, the reply is empty:
  // the server could not handle the request.
  if (!Call(input, &output) || !output.has_id()) return ClearResult::kNoAnswer;
  return output.error_code() == commands::Output::SESSION_SUCCESS
             ? ClearResult::kCleared
             : ClearResult::kFailed;
}

bool Client::Shutdown() {
  CallCommand(commands::Input::SHUTDOWN);
  if (!server_launcher_->WaitServer(server_process_id_)) {
    LOG(ERROR) << "Cannot shutdown the server";
    return false;
  }
  return true;
}

bool Client::SyncData() {
  // A failed save is a command result. Do not reconnect or replay input.
  commands::Input input;
  InitInput(&input);
  input.set_type(commands::Input::SYNC_DATA);
  commands::Output output;
  return Call(input, &output) &&
         output.error_code() == commands::Output::SESSION_SUCCESS;
}

bool Client::Reload() { return CallCommand(commands::Input::RELOAD); }

bool Client::Cleanup() { return CallCommand(commands::Input::CLEANUP); }

bool Client::NoOperation() {
  return CallCommand(commands::Input::NO_OPERATION);
}

// PingServer ignores all server status
bool Client::PingServer() const {
  return PingServerUntil(absl::InfiniteFuture());
}

bool Client::PingServerUntil(absl::Time deadline) const {
  const auto in_time = [deadline] {
    return deadline == absl::InfiniteFuture() || Clock::GetAbslTime() < deadline;
  };
  if (!in_time()) return false;
  const bool answered =
      Ping([&](IPCClientInterface& client, absl::string_view request) {
        std::string response;
        absl::Duration timeout = timeout_;
        if (deadline != absl::InfiniteFuture()) {
          // Looking up the launchd job can itself consume part of the budget.
          absl::Duration remaining = deadline - Clock::GetAbslTime();
#ifdef __APPLE__
          remaining = IPCClient::TimeoutPerOperation(remaining);
#endif  // __APPLE__
          if (remaining < absl::Milliseconds(1)) return false;
          timeout = timeout < absl::ZeroDuration()
                        ? remaining
                        : std::min(timeout, remaining);
        }
        return client.Call(request, &response, timeout);
      });
  // Synchronous port lookup in Call has no send/receive timeout.
  return answered && in_time();
}

bool Client::PingServerFor(absl::Duration limit) const {
  return Ping([limit](IPCClientInterface& client, absl::string_view request) {
    std::string response;
    return client.CallWithin(request, &response, limit);
  });
}

bool Client::Ping(
    absl::FunctionRef<bool(IPCClientInterface&, absl::string_view)> call)
    const {
  if (client_factory_ == nullptr) return false;

  commands::Input input;
  InitInput(&input);
  input.set_type(commands::Input::NO_OPERATION);

  std::unique_ptr<IPCClientInterface> client(client_factory_->NewClient(
      kServerAddress, server_launcher_->server_program()));

  if (client == nullptr) {
    LOG(ERROR) << "Cannot make client object";
    return false;
  }

  if (!client->Connected()) {
    LOG(ERROR) << "Connection failure to " << kServerAddress;
    return false;
  }

  std::string request;
  if (!input.SerializeToString(&request)) {
    LOG(ERROR) << "SerializeToString failed";
    return false;
  }

  if (!call(*client, request)) {
    LOG(ERROR) << "Ping failed: " << client->GetLastIPCError();
    return false;
  }
  return true;
}

bool Client::CallCommand(commands::Input::CommandType type) {
  commands::Input input;
  InitInput(&input);
  input.set_type(type);
  commands::Output output;
  return Call(input, &output);
}

bool Client::CallAndCheckVersion(const commands::Input &input,
                                 commands::Output *output) {
  if (!Call(input, output)) {
    if (server_protocol_version_ != IPC_PROTOCOL_VERSION) {
      LOG(ERROR) << "version mismatch: " << server_protocol_version_ << " "
                 << static_cast<int>(IPC_PROTOCOL_VERSION);
      server_status_ = SERVER_VERSION_MISMATCH;
    }
    return false;
  }

  return true;
}

bool Client::Call(const commands::Input &input, commands::Output *output) {
  out_of_time_ = false;
  MOZC_VLOG(2) << "Command type: "
               << commands::Input::CommandType_Name(input.type());

  // don't repeat Call() if the status is either
  // SERVER_FATAL, SERVER_TIMEOUT, or SERVER_BROKEN_MESSAGE
  if (server_status_ >= SERVER_TIMEOUT) {
    LOG(ERROR) << "Don't repat the same status: " << server_status_;
    return false;
  }

  if (client_factory_ == nullptr) {
    return false;
  }

  // Serialize
  std::string request;
  if (!input.SerializeToString(&request)) {
    LOG(ERROR) << "SerializeToString failed";
    return false;
  }

  // Call IPC
  std::unique_ptr<IPCClientInterface> client(client_factory_->NewClient(
      kServerAddress, server_launcher_->server_program()));

  // set client protocol version.
  // When an error occurs inside Connected() function,
  // the server_protocol_version_ may be set to
  // the default value defined in .proto file.
  // This caused an mis-version-detection.
  // To avoid such situation, we set the client protocol version
  // before calling IPC request.
  server_protocol_version_ = IPC_PROTOCOL_VERSION;
  server_product_version_ = Version::GetMozcVersion();
  server_process_id_ = 0;

  if (client == nullptr) {
    LOG(ERROR) << "Cannot make client object";
    server_status_ = SERVER_FATAL;
    return false;
  }

  if (!client->Connected()) {
    LOG(ERROR) << "Connection failure to " << kServerAddress;
    // if the status is not SERVER_UNKNOWN, it means that
    // the server WAS working as correctly.
    if (server_status_ != SERVER_UNKNOWN) {
      server_status_ = SERVER_SHUTDOWN;
    }
    return false;
  }

  server_protocol_version_ = client->GetServerProtocolVersion();
  server_product_version_ = client->GetServerProductVersion();
  server_process_id_ = client->GetServerProcessId();

  if (server_protocol_version_ != IPC_PROTOCOL_VERSION) {
    LOG(ERROR) << "Server version mismatch. skipped to update the status here";
    return false;
  }

  if (!Exchange(*client, request)) {
    LOG(ERROR) << "Call failure, command type: " << input.type();
    return false;
  }

  if (!output->ParseFromString(response_)) {
    LOG(ERROR) << "Parse failure, command type: " << input.type();
    server_status_ = SERVER_BROKEN_MESSAGE;
    return false;
  }

  DCHECK(server_status_ == SERVER_OK ||
         server_status_ == SERVER_INVALID_SESSION ||
         server_status_ == SERVER_SHUTDOWN ||
         server_status_ == SERVER_UNKNOWN /* during StartServer() */)
      << " " << server_status_;

  MOZC_VLOG(2) << "Response, command type: "
               << commands::Input::CommandType_Name(input.type())
               << ", error: " << output->error_code();

  return true;
}

bool Client::Exchange(IPCClientInterface& client, const std::string& request) {
  const absl::Time since = patience_ ? UptimeNow() : absl::InfinitePast();
  if (SendWithin(client, request)) {
    if (patience_) StartRecord::Get().Answered(server_process_id_);
    return true;
  }
  // Nothing was sent.
  if (out_of_time_) return false;
  if (client.GetLastIPCError() != IPC_TIMEOUT_ERROR) {
    // server crash
    server_status_ = SERVER_SHUTDOWN;
    return false;
  }
  server_status_ = SERVER_TIMEOUT;
  if (patience_) {
    StartRecord::Get().TimedOut(server_process_id_, *patience_, since);
  }
  return false;
}

bool Client::SendWithin(IPCClientInterface& client,
                        const std::string& request) {
  if (!patience_) return client.Call(request, &response_, timeout_);
  const ConverterTime::Running running;
  const absl::Duration left = patience_->deadline - ConverterTime::Now();
  out_of_time_ = left < absl::Milliseconds(1);
  return !out_of_time_ && client.CallWithin(request, &response_, left);
}

bool Client::StartServer() {
  if (server_launcher_ != nullptr) {
    return server_launcher_->StartServer(this);
  }
  return true;
}

void Client::OnFatal(ServerLauncherInterface::ServerErrorType type) {
  if (server_launcher_ != nullptr) {
    server_launcher_->OnFatal(type);
  }
}

void Client::InitInput(commands::Input *input) const {
  input->set_id(id_);
  if (preferences_ != nullptr) {
    *input->mutable_config() = *preferences_;
  }
}

bool Client::EndOldServer(bool answers) {
  if (answers) {
    // use shutdown command if the protocol version is compatible
    if (Shutdown()) return true;
    LOG(ERROR) << "Shutdown command failed";
  }

  // force to terminate the process if protocol version is not compatible
  if (!server_launcher_->ForceTerminateServer(kServerAddress)) {
    LOG(ERROR) << "ForceTerminateProcess failed";
    server_status_ = SERVER_BROKEN_MESSAGE;
    return false;
  }

  if (!server_launcher_->WaitServer(server_process_id_)) {
    LOG(ERROR) << "Cannot terminate server process";
  }
  return true;
}

// Whatever it does, this request comes to nothing: the next one finds the
// converter that takes its place.
bool Client::EndOldWithin(bool answers) {
  server_status_ = SERVER_SHUTDOWN;
  if (!patience_->replaces) return false;
  StartRecord& record = StartRecord::Get();
  switch (record.MeetOld(server_process_id_)) {
    case StartRecord::Old::kWait:
      return false;
    case StartRecord::Old::kPermanent:
      LOG(ERROR) << "Server version mismatch even after server reboot";
      server_status_ = SERVER_BROKEN_MESSAGE;
      return false;
    case StartRecord::Old::kForce:
      answers = false;
      break;
    case StartRecord::Old::kEnd:
      break;
  }
  const uint32_t pid = server_process_id_;
  if (answers) {
    // One that does not answer this either is met again by the next request.
    if (!CallCommand(commands::Input::SHUTDOWN)) return false;
  } else if (!server_launcher_->ForceTerminateServer(kServerAddress)) {
    LOG(ERROR) << "ForceTerminateProcess failed";
    server_status_ = SERVER_BROKEN_MESSAGE;
    return false;
  }
  server_status_ = SERVER_SHUTDOWN;
  record.Ending(pid);
  return false;
}

bool Client::CheckVersionOrRestartServerInternal(const commands::Input &input,
                                                 commands::Output *output) {
  for (int trial = 0; trial < 2; ++trial) {
    const bool call_result = Call(input, output);

    if (!call_result && server_protocol_version_ > IPC_PROTOCOL_VERSION) {
      LOG(ERROR) << "Server version is newer than client version.";
      server_status_ = SERVER_VERSION_MISMATCH;
      return false;
    }

    const bool version_upgraded = Version::CompareVersion(
        server_product_version_, Version::GetMozcVersion());

    // if the server version is older than client version or
    // protocol version is updated, force to reboot the server.
    // if the version is even unchanged after the reboot, goes to
    // SERVER_VERSION_MISMATCH state, which brings the client into
    // SERVER_FATAL state finally.
    if ((call_result && version_upgraded) ||
        (!call_result && server_protocol_version_ < IPC_PROTOCOL_VERSION)) {
      LOG(WARNING) << "Version Mismatch: " << server_product_version_ << " "
                   << Version::GetMozcVersion() << " "
                   << server_protocol_version_ << " "
                   << static_cast<int>(IPC_PROTOCOL_VERSION) << " " << trial;
      if (trial > 0) {
        LOG(ERROR) << "Server version mismatch even after server reboot";
        server_status_ = SERVER_BROKEN_MESSAGE;
        return false;
      }

      if (patience_) return EndOldWithin(/*answers=*/call_result);
      if (!EndOldServer(/*answers=*/call_result)) return false;

      server_status_ = SERVER_UNKNOWN;
      if (!EnsureConnection()) {
        server_status_ = SERVER_VERSION_MISMATCH;
        LOG(ERROR) << "Ensure Connection failed";
        return false;
      }

      continue;
    }

    if (!call_result) {
      LOG(ERROR) << "Call() failed";
      return false;
    }

    return true;
  }

  return false;
}

void Client::Reset() {
  server_status_ = SERVER_UNKNOWN;
  server_protocol_version_ = 0;
  server_process_id_ = 0;
}

bool Client::TranslateProtoBufToMozcToolArg(const commands::Output &output,
                                            std::string *mode) {
  if (!output.has_launch_tool_mode() || mode == nullptr) {
    return false;
  }

  switch (output.launch_tool_mode()) {
    case commands::Output::CONFIG_DIALOG:
      mode->assign("config_dialog");
      break;
    case commands::Output::DICTIONARY_TOOL:
      mode->assign("dictionary_tool");
      break;
    case commands::Output::WORD_REGISTER_DIALOG:
      mode->assign("word_register_dialog");
      break;
    case commands::Output::NO_TOOL:
    default:
      // do nothing
      return false;
      break;
  }

  return true;
}

bool Client::LaunchToolWithProtoBuf(const commands::Output &output) {
  std::string mode;
  if (!TranslateProtoBufToMozcToolArg(output, &mode)) {
    return false;
  }

  // TODO(nona): extends output message to support extra argument.
  return LaunchTool(mode, "");
}

bool Client::LaunchTool(absl::string_view mode,
                        const absl::string_view extra_arg) {
  // Don't execute any child process if the parent process is not
  // in proper runlevel.
  if (!IsValidRunLevel()) {
    return false;
  }

  // Validate |mode|.
  // TODO(taku): better to validate the parameter more carefully.
  constexpr size_t kModeMaxSize = 32;
  if (mode.empty() || mode.size() >= kModeMaxSize) {
    LOG(ERROR) << "Invalid mode: " << mode;
    return false;
  }

  if (mode == "administration_dialog") {

    return false;
  }

#if defined(__linux__)
  std::string arg = absl::StrCat("--mode=", mode);
  if (!extra_arg.empty()) {
    absl::StrAppend(&arg, " ", extra_arg);
  }
  if (!mozc::Process::SpawnMozcProcess(kMozcTool, arg)) {
    LOG(ERROR) << "Cannot execute: " << kMozcTool << " " << arg;
    return false;
  }
#endif  // __linux__

  // TODO(taku): move MacProcess inside SpawnMozcProcess.
  // TODO(taku): support extra_arg.
#ifdef __APPLE__
  if (!MacProcess::LaunchMozcTool(mode)) {
    LOG(ERROR) << "Cannot execute: " << mode;
    return false;
  }
#endif  // __APPLE__

  return true;
}

bool Client::OpenBrowser(absl::string_view url) {
  if (!IsValidRunLevel()) {
    return false;
  }

  if (!Process::OpenBrowser(url)) {
    LOG(ERROR) << "Process::OpenBrowser failed.";
    return false;
  }

  return true;
}

namespace {

ClientFactoryInterface *g_client_factory = nullptr;

}  // namespace

std::unique_ptr<ClientInterface> ClientFactory::NewClient() {
  if (g_client_factory == nullptr) {
    return std::make_unique<Client>();
  } else {
    return g_client_factory->NewClient();
  }
}

void ClientFactory::SetClientFactory(ClientFactoryInterface *client_factory) {
  g_client_factory = client_factory;
}
}  // namespace client
}  // namespace mozc
