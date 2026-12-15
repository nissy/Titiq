// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "mac/swift_input_candidate/ProductPort.h"

#include <cstdint>
#include <memory>
#include <utility>

#include "client/admitted_peer.h"
#include "client/client.h"
#include "mac/swift_input_candidate/Controller.h"
#include "protocol/commands.pb.h"

namespace mozc::client {

// Candidate-only assembly boundary. No signature verifier or mint exists
// here: this step can only consume a proof produced by a trusted admission.
class MacPeerAdmission {
 public:
  static bool IsSystem(const AdmittedPeer& peer) {
    return peer.HasOrigin(AdmittedPeer::Origin::kSystem);
  }
};

}  // namespace mozc::client

namespace mozc::mac_candidate {
namespace {

class PreparedProductPort final : public Connection {
 public:
  explicit PreparedProductPort(std::unique_ptr<client::AdmittedPeer> peer)
      : peer_(std::move(peer)) {}

  ~PreparedProductPort() override {
    if (edit_ && edit_->id()) {
      client_->ClosePreparedEdit(*edit_);
    }
  }

  uint64_t Open() override {
    if (!peer_) return 0;
    client_ = std::make_unique<client::Client>();
    auto delivery = client::Client::EditDelivery::kNotSent;
    edit_ = client_->OpenPreparedEdit(std::move(peer_), delivery);
    return edit_ ? edit_->id() : 0;
  }

  TQTrialDelivery Send(const commands::Input& input,
                       commands::Output& output) override {
    output.Clear();
    if (!edit_ || !edit_->id() || input.id() != edit_->id() ||
        input.type() != commands::Input::SEND_KEY || !input.has_key()) {
      return TQTrialDeliveryNotSent;
    }
    using Delivery = client::Client::EditDelivery;
    switch (client_->SendPreparedKey(*edit_, input.key(), input.context(),
                                     output)) {
      case Delivery::kNotSent:
        return TQTrialDeliveryNotSent;
      case Delivery::kUnknown:
        return TQTrialDeliveryUnknown;
      case Delivery::kReply:
        return TQTrialDeliveryReply;
    }
    return TQTrialDeliveryUnknown;
  }

 private:
  std::unique_ptr<client::AdmittedPeer> peer_;
  std::unique_ptr<client::Client> client_;
  std::unique_ptr<client::Client::PreparedEdit> edit_;
};

}  // namespace

std::unique_ptr<Connection> MakeProductPort(
    std::unique_ptr<client::AdmittedPeer> peer) {
  if (!peer || !client::MacPeerAdmission::IsSystem(*peer)) return nullptr;
  return std::make_unique<PreparedProductPort>(std::move(peer));
}

}  // namespace mozc::mac_candidate
