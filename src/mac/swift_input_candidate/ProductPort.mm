// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "mac/swift_input_candidate/ProductPort.h"

#include <cstdint>
#include <memory>
#include <utility>

#include "client/admitted_peer.h"
#include "client/client.h"
#include "mac/swift_input_candidate/Controller.h"
#include "mac/swift_input_candidate/MacPeerAdmission.h"
#include "protocol/commands.pb.h"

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
    return SendPreparedInput(client_.get(), edit_.get(), input, output);
  }

 private:
  std::unique_ptr<client::AdmittedPeer> peer_;
  std::unique_ptr<client::Client> client_;
  std::unique_ptr<client::Client::PreparedEdit> edit_;
};

}  // namespace

TQTrialDelivery SendPreparedInput(client::Client* owner,
                                  client::Client::PreparedEdit* edit,
                                  const commands::Input& input,
                                  commands::Output& output) {
  output.Clear();
  const uint64_t session = edit ? edit->id() : 0;
  if (!owner || !session || input.id() != session ||
      input.type() != commands::Input::SEND_KEY || !input.has_key()) {
    return TQTrialDeliveryNotSent;
  }

  using Delivery = client::Client::EditDelivery;
  switch (owner->SendPreparedKey(*edit, input.key(), input.context(), output)) {
    case Delivery::kNotSent:
      return TQTrialDeliveryNotSent;
    case Delivery::kUnknown:
      return TQTrialDeliveryUnknown;
    case Delivery::kReply:
      return TQTrialDeliveryReply;
  }
  return TQTrialDeliveryUnknown;
}

std::unique_ptr<Connection> MakeProductPort(
    std::unique_ptr<client::AdmittedPeer> peer) {
  if (!peer || !client::MacPeerAdmission::IsSystem(*peer)) return nullptr;
  return std::make_unique<PreparedProductPort>(std::move(peer));
}

}  // namespace mozc::mac_candidate
