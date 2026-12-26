// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_CLIENT_CONVERTER_FAKE_H_
#define MOZC_CLIENT_CONVERTER_FAKE_H_

#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "absl/strings/string_view.h"
#include "absl/time/time.h"
#include "base/version.h"
#include "client/client_interface.h"
#include "ipc/ipc.h"
#include "protocol/commands.pb.h"

namespace mozc::client {

// A converter without a process: its sessions keep what was typed, end when
// it stops, and it can answer late. Time is the test's own.
class ConverterFake final : public IPCClientFactoryInterface {
 public:
  std::unique_ptr<IPCClientInterface> NewClient(absl::string_view,
                                                absl::string_view) override {
    return std::make_unique<Connection>(*this);
  }
  std::unique_ptr<IPCClientInterface> NewClient(
      absl::string_view name) override {
    return NewClient(name, "");
  }

  void Start() {
    ++pid;
    running = true;
  }
  void Stop() {
    running = false;
    sessions.clear();
  }

  int Count(commands::Input::CommandType type) const {
    int count = 0;
    for (const auto& input : received) count += input.type() == type;
    return count;
  }

  // What the converter read, in order.
  std::vector<commands::Input> received;
  std::vector<absl::Duration> timeouts;
  struct Session {
    std::string text;
    commands::CompositionMode mode = commands::HIRAGANA;
    bool is_private = false;
  };
  std::map<uint64_t, Session> sessions;

  absl::Time now = absl::UnixEpoch() + absl::Hours(1);
  bool running = false;
  uint32_t pid = 100;
  uint32_t protocol = IPC_PROTOCOL_VERSION;
  std::string product = Version::GetMozcVersion();
  // How long the answer to an input takes.
  std::function<absl::Duration(const commands::Input&)> delay;
  // Whether an answer that came too late still had its effect.
  bool acts_late = true;
  // Runs as each input arrives, before it is answered. It may Stop().
  std::function<void(const commands::Input&)> on_input;
  // Another text than the one typed, as after a changed dictionary.
  std::string converts_to;

 private:
  class Connection final : public IPCClientInterface {
   public:
    explicit Connection(ConverterFake& fake) : fake_(fake) {}
    bool Connected() const override { return fake_.running; }
    uint32_t GetServerProtocolVersion() const override {
      return fake_.protocol;
    }
    absl::string_view GetServerProductVersion() const override {
      return fake_.product;
    }
    uint32_t GetServerProcessId() const override { return fake_.pid; }
    IPCErrorType GetLastIPCError() const override { return error_; }

    bool Call(absl::string_view request, std::string* response,
              absl::Duration timeout) override {
      commands::Input input;
      if (!input.ParseFromString(request)) return false;
      fake_.timeouts.push_back(timeout);
      const absl::Duration delay =
          fake_.delay ? fake_.delay(input) : absl::ZeroDuration();
      if (delay > timeout) {
        fake_.now += timeout;
        error_ = IPC_TIMEOUT_ERROR;
        if (fake_.acts_late) fake_.Answer(input);
        return false;
      }
      fake_.now += delay;
      if (fake_.on_input) fake_.on_input(input);
      if (!fake_.running) {
        error_ = IPC_READ_ERROR;
        return false;
      }
      return fake_.Answer(input).SerializeToString(response);
    }

   private:
    ConverterFake& fake_;
    IPCErrorType error_ = IPC_NO_ERROR;
  };

  commands::Output Answer(const commands::Input& input) {
    using C = commands::SessionCommand;
    received.push_back(input);
    commands::Output output;
    if (input.type() == commands::Input::CREATE_SESSION) {
      sessions[++last_id_];
      output.set_id(last_id_);
      return output;
    }
    if (input.type() == commands::Input::GET_CONFIG) {
      output.set_id(input.id());
      output.mutable_config();
      return output;
    }
    if (input.type() == commands::Input::NO_OPERATION ||
        input.type() == commands::Input::DELETE_SESSION) {
      output.set_id(input.id());
      return output;
    }
    const auto it = sessions.find(input.id());
    if (it == sessions.end()) {
      output.set_id(0);
      output.set_error_code(commands::Output::SESSION_FAILURE);
      return output;
    }
    Session& session = it->second;
    output.set_id(input.id());
    if (input.type() == commands::Input::SET_REQUEST) return output;
    if (input.context().input_field_type() == commands::Context::PASSWORD) {
      session.is_private = true;
    }
    output.set_private_input(session.is_private);
    if (input.type() == commands::Input::SEND_KEY &&
        input.key().has_key_code()) {
      session.text += static_cast<char>(input.key().key_code());
      output.set_consumed(true);
    } else if (input.type() == commands::Input::SEND_COMMAND) {
      switch (input.command().type()) {
        case C::SWITCH_COMPOSITION_MODE:
        case C::TURN_ON_IME:
          session.mode = input.command().composition_mode();
          output.set_consumed(true);
          break;
        case C::SUBMIT:
          if (!session.text.empty()) {
            output.mutable_result()->set_type(commands::Result::STRING);
            output.mutable_result()->set_value(session.text);
          }
          session.text.clear();
          output.set_consumed(true);
          break;
        case C::RESET_CONTEXT:
          session = Session{.mode = session.mode};
          break;
        default:
          break;
      }
    }
    output.set_mode(session.mode);
    if (!session.text.empty()) {
      auto* segment = output.mutable_preedit()->add_segment();
      segment->set_annotation(commands::Preedit::Segment::UNDERLINE);
      segment->set_value(converts_to.empty() ? session.text : converts_to);
      segment->set_value_length(session.text.size());
      segment->set_key(session.text);
      output.mutable_preedit()->set_cursor(session.text.size());
    }
    return output;
  }

  uint64_t last_id_ = 0;
};

}  // namespace mozc::client

#endif  // MOZC_CLIENT_CONVERTER_FAKE_H_
