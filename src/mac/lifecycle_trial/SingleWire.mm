// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "mac/lifecycle_trial/SingleWire.h"

#include <utility>

#ifndef TITIQ_VERIFY_INSTANCE
#error Synthetic peer evidence belongs to the isolated verification build only.
#endif

namespace mozc::mac_trial {
class SingleWire::Channel final : public client::FixedPeerChannel {
 public:
  Channel(SingleWire& wire, client::PeerObservation observation) : wire_(wire), peer_(observation) {}

  std::optional<client::PeerObservation> Observe() const override {
    ++wire_.channels;
    if (wire_.fault == Fault::kBefore || wire_.fault == Fault::kNoEndpoint) return std::nullopt;
    auto observation = peer_;
    if (wire_.fault == Fault::kOtherGeneration) ++observation.generation.generation;
    return observation;
  }

  std::optional<client::PeerReply> SendOnce(const client::PeerRequest& request, absl::string_view bytes,
                                            absl::Duration timeout) override {
    commands::Command cmd;
    auto& record = wire_.calls.emplace_back();
    if (!record.input.ParseFromString(std::string(bytes))) return std::nullopt;
    *cmd.mutable_input() = record.input;
    record.evaluated = wire_.handler_.EvalCommand(&cmd);
    record.evaluation_result = cmd.output().has_result();
    record.engine_candidate_rows = cmd.output().candidate_window().candidate_size();
    if (!record.evaluated) return std::nullopt;
    auto* out = cmd.mutable_output();
    client::PeerReply reply{peer_, request.sequence, {}};
    switch (std::exchange(wire_.fault, Fault::kNone)) {
      case Fault::kLost: return std::nullopt;
      case Fault::kWrongId: out->set_id(out->id() + 1); break;
      case Fault::kMissingConsumed: out->clear_consumed(); break;
      case Fault::kUnsupported: out->set_url("fixture-only-unsupported-effect"); break;
      case Fault::kUnknownEnum:
        out->clear_error_code();
        out->mutable_unknown_fields()->AddVarint(11, 999);
        break;
      case Fault::kMalformed:
        reply.output = "\x80";
        return reply;
      case Fault::kForeignReply: ++reply.source.endpoint.process_version; break;
      case Fault::kStaleReply: --reply.sequence; break;
      case Fault::kNone:
      case Fault::kBefore:
      case Fault::kNoEndpoint:
      case Fault::kUnverified:
      case Fault::kOtherGeneration: break;
    }
    if (!out->SerializeToString(&reply.output)) return std::nullopt;
    return reply;
  }

 private:
  SingleWire& wire_;
  const client::PeerObservation peer_;
};

std::unique_ptr<IPCClientInterface> SingleWire::NewClient(absl::string_view) {
  ++legacy_factory;
  return nullptr;
}
std::unique_ptr<IPCClientInterface> SingleWire::NewClient(absl::string_view name, absl::string_view) {
  return NewClient(name);
}

std::unique_ptr<client::Client::PreparedEdit> SingleWire::Prepare(client::Client& target,
                                                                bool useSystemAdmission) {
  ++openings;
  using Peer = client::AdmittedPeer;
  const auto epoch = static_cast<uint64_t>(openings);
  const client::PeerObservation synthetic{
      .endpoint = {epoch, 501, 42, 777, fault != Fault::kUnverified},
      .generation = {IPC_PROTOCOL_VERSION, epoch + 10, {epoch, 42}},
  };
  std::unique_ptr<Channel> channel;
  if (fault != Fault::kNoEndpoint) channel = std::make_unique<Channel>(*this, synthetic);
  auto peer = Peer::Admit(Peer::Origin::kFixture, std::move(channel), synthetic, IPC_PROTOCOL_VERSION, 501, 42);
  if (peer) ++admitted_fixture;
  if (useSystemAdmission) return target.OpenPreparedEdit(std::move(peer), setup);
  return target.OpenPreparedEditImpl(std::move(peer), Peer::Origin::kFixture, setup);
}

client::Client::EditDelivery SingleWire::SendPassivePreview(
    client::Client& target, client::Client::PreparedEdit& edit,
    const commands::Input& input, commands::Output& output) {
  return target.SendPreparedKeyImpl(edit, input.key(), input.context(), output, true);
}

namespace {
// If the prepared route mistakenly reaches either legacy factory or launcher,
// it still cannot touch the workstation's actual registered service.
class WatchNoLauncher final : public client::ServerLauncherInterface {
 public:
  explicit WatchNoLauncher(SingleWire& owner) : owner_(owner) {}
  bool StartServer(client::ClientInterface*) override { ++owner_.starts; return false; }
  bool ForceTerminateServer(absl::string_view) override { ++owner_.forced_stops; return false; }
  bool WaitServer(uint32_t) override { return false; }
  void OnFatal(ServerErrorType) override {}
  std::string server_program() const override { return {}; }
  void set_suppress_error_dialog(bool) override {}
 private:
  SingleWire& owner_;
};

class PreparedEndpoint final : public mac_candidate::Connection {
 public:
  PreparedEndpoint(SingleWire& wire, bool product, bool passive_preview = false)
      : wire_(wire), product_(product), passive_preview_(passive_preview) {}
  ~PreparedEndpoint() override { Release(); }
  bool ProvidesDisplayOnlyCandidates() const override { return passive_preview_; }

  uint64_t Open() override {
    Release();
    client_ = std::make_unique<client::Client>();
    client_->SetIPCClientFactory(&wire_);
    client_->SetServerLauncher(std::make_unique<WatchNoLauncher>(wire_));
    edit_ = wire_.Prepare(*client_, product_);
    return edit_ ? edit_->id() : 0;
  }

  TQTrialDelivery Send(const commands::Input& input, commands::Output& out) override {
    ++wire_.editor_calls;
    out.Clear();
    using Delivery = client::Client::EditDelivery;
    wire_.latest = !edit_ || !input.has_key() || input.id() != edit_->id() ||
        input.type() != commands::Input::SEND_KEY ? Delivery::kNotSent :
        passive_preview_ ? wire_.SendPassivePreview(*client_, *edit_, input, out) :
                           client_->SendPreparedKey(*edit_, input.key(), input.context(), out);
    if (wire_.latest != Delivery::kReply && out.ByteSizeLong() != 0) wire_.invalid_exposed = true;
    switch (wire_.latest) {
      case Delivery::kNotSent: return TQTrialDeliveryNotSent;
      case Delivery::kUnknown: return TQTrialDeliveryUnknown;
      case Delivery::kReply: return TQTrialDeliveryReply;
    }
  }

 private:
  void Release() {
    if (edit_) client_->ClosePreparedEdit(*edit_);
    edit_.reset();
    client_.reset();
  }
  SingleWire& wire_;
  const bool product_;
  const bool passive_preview_;
  std::unique_ptr<client::Client> client_;
  std::unique_ptr<client::Client::PreparedEdit> edit_;
};
}  // namespace

std::unique_ptr<mac_candidate::Connection> SingleWire::MakeEndpoint(bool useSystemAdmission) {
  return std::make_unique<PreparedEndpoint>(*this, useSystemAdmission);
}

std::unique_ptr<mac_candidate::Connection> SingleWire::MakePassivePreviewEndpoint() {
  return std::make_unique<PreparedEndpoint>(*this, false, true);
}
}  // namespace mozc::mac_trial

@implementation TQPreparedClient {
  std::unique_ptr<mozc::mac_candidate::Connection> _endpoint;
  uint64_t _session;
}

+ (instancetype)prepareWithWire:(mozc::mac_trial::SingleWire*)wire {
  TQPreparedClient* handle = [TQPreparedClient new];
  handle->_endpoint = wire->MakeEndpoint();
  handle->_session = handle->_endpoint->Open();
  return handle->_session ? handle : nil;
}

- (TQTrialReply*)send:(TQKeyPacket*)packet secure:(BOOL)secure {
  mozc::commands::Input input;
  input.set_type(mozc::commands::Input::SEND_KEY);
  input.set_id(_session);
  *input.mutable_key() = packet->key;
  if (secure) input.mutable_context()->set_input_field_type(mozc::commands::Context::PASSWORD);
  mozc::commands::Output out;
  const auto receipt = _endpoint->Send(input, out);
  return ReplyFacts(receipt == TQTrialDeliveryReply, out, nil, receipt);
}
@end
