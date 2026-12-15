// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "mac/lifecycle_trial/SingleWire.h"

#include <utility>

#include "base/version.h"

namespace mozc::mac_trial {
class SingleWire::Connection final : public IPCClientInterface {
 public:
  explicit Connection(SingleWire* wire) : wire_(wire) {}
  bool Connected() const override { return wire_->fault != Fault::kBefore; }
  uint32_t GetServerProtocolVersion() const override { return IPC_PROTOCOL_VERSION; }
  absl::string_view GetServerProductVersion() const override { return version_; }
  uint32_t GetServerProcessId() const override { return 0; }
  IPCErrorType GetLastIPCError() const override { return error_; }

  bool Call(absl::string_view bytes, std::string* response, absl::Duration) override {
    commands::Command cmd;
    auto& record = wire_->calls.emplace_back();
    if (!record.input.ParseFromString(std::string(bytes))) return false;
    *cmd.mutable_input() = record.input;
    record.evaluated = wire_->handler_.EvalCommand(&cmd);
    record.evaluation_result = cmd.output().has_result();
    if (!record.evaluated) return false;
    auto* out = cmd.mutable_output();
    switch (std::exchange(wire_->fault, Fault::kNone)) {
      case Fault::kLost:
        error_ = IPC_TIMEOUT_ERROR;
        return false;
      case Fault::kWrongId: out->set_id(out->id() + 1); break;
      case Fault::kMissingConsumed: out->clear_consumed(); break;
      case Fault::kUnsupported: out->set_url("fixture-only-unsupported-effect"); break;
      case Fault::kUnknownEnum:
        out->clear_error_code();
        out->mutable_unknown_fields()->AddVarint(11, 999);
        break;
      case Fault::kMalformed:
        *response = "\x80";  // Unterminated varint: no parseable Output.
        return true;
      case Fault::kNone:
      case Fault::kBefore: break;
    }
    return out->SerializeToString(response);
  }

 private:
  SingleWire* const wire_;
  IPCErrorType error_ = IPC_NO_ERROR;
  const std::string version_ = Version::GetMozcVersion();
};

std::unique_ptr<IPCClientInterface> SingleWire::NewClient(absl::string_view) {
  ++channels;
  return std::make_unique<Connection>(this);
}

std::unique_ptr<IPCClientInterface> SingleWire::NewClient(absl::string_view name,
                                                        absl::string_view) {
  return NewClient(name);
}

namespace {
class WatchNoLauncher final : public client::ServerLauncherInterface {
 public:
  explicit WatchNoLauncher(SingleWire* owner) : owner_(owner) {}
  bool StartServer(client::ClientInterface*) override { ++owner_->starts; return false; }
  bool ForceTerminateServer(absl::string_view) override { ++owner_->forced_stops; return false; }
  bool WaitServer(uint32_t) override { return false; }
  void OnFatal(ServerErrorType) override {}
  std::string server_program() const override { return {}; }
  void set_suppress_error_dialog(bool) override {}
 private:
  SingleWire* const owner_;
};
}  // namespace
}  // namespace mozc::mac_trial

@implementation TQPreparedClient {
  // Capability is destroyed before its Client, and never exposed separately.
  std::unique_ptr<mozc::client::Client> _client;
  std::unique_ptr<mozc::client::Client::PreparedEdit> _capability;
  mozc::mac_trial::SingleWire* _wire;
}

+ (instancetype)prepareWithWire:(mozc::mac_trial::SingleWire*)wire {
  TQPreparedClient* handle = [TQPreparedClient new];
  handle->_wire = wire;
  handle->_client = std::make_unique<mozc::client::Client>();
  handle->_client->SetIPCClientFactory(wire);
  handle->_client->SetServerLauncher(std::make_unique<mozc::mac_trial::WatchNoLauncher>(wire));
  handle->_capability = handle->_client->OpenPreparedEdit(wire->setup);
  return handle->_capability ? handle : nil;
}

- (void)dealloc {
  if (_capability) _client->ClosePreparedEdit(*_capability);
}

- (TQTrialReply*)send:(TQKeyPacket*)packet secure:(BOOL)secure {
  ++_wire->editor_calls;
  mozc::commands::Context context;
  if (secure) context.set_input_field_type(mozc::commands::Context::PASSWORD);
  mozc::commands::Output out;
  const auto state = _client->SendPreparedKey(*_capability, packet->key, context, out);
  _wire->latest = state;
  using Delivery = mozc::client::Client::EditDelivery;
  const auto receipt = state == Delivery::kReply ? TQTrialDeliveryReply :
      (state == Delivery::kNotSent ? TQTrialDeliveryNotSent : TQTrialDeliveryUnknown);
  if (state != Delivery::kReply && out.ByteSizeLong() != 0) _wire->invalid_exposed = true;
  return ReplyFacts(state == Delivery::kReply, out, nil, receipt);
}
@end
