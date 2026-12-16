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

TQTrialDelivery SendPreparedInput(client::Client* owner,
                                  client::Client::PreparedEdit* edit,
                                  const commands::Input& input,
                                  commands::Output& output);

class PreparedProductPort final : public Connection {
 public:
  explicit PreparedProductPort(std::unique_ptr<client::AdmittedPeer> peer)
      : peer_(std::move(peer)) {}

#if defined(__APPLE__) && defined(TITIQ_VERIFY_INSTANCE)
  PreparedProductPort(std::unique_ptr<client::Client> owner,
                      std::unique_ptr<client::Client::PreparedEdit> prepared)
      : client_(std::move(owner)), edit_(std::move(prepared)) {}
#endif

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

}  // namespace

std::unique_ptr<Connection> MakeProductPort(
    std::unique_ptr<client::AdmittedPeer> peer) {
  if (!peer || !client::MacPeerAdmission::IsSystem(*peer)) return nullptr;
  return std::make_unique<PreparedProductPort>(std::move(peer));
}

}  // namespace mozc::mac_candidate

#if defined(__APPLE__) && defined(TITIQ_VERIFY_INSTANCE)
namespace mozc::mac_trial {

std::unique_ptr<mac_candidate::Connection> LocalHarnessProof::OpenPreparedPort(
    std::unique_ptr<client::Client> owner, std::unique_ptr<client::AdmittedPeer> peer,
    client::Client::EditDelivery& delivery, uint64_t& session) {
  using Client = client::Client;
  delivery = Client::EditDelivery::kNotSent;
  session = 0;
  if (!owner || !peer) return nullptr;
  auto edit = owner->OpenPreparedEditImpl(std::move(peer),
      client::AdmittedPeer::Origin::kLocalHarness, delivery);
  if (!edit || delivery != Client::EditDelivery::kReply) return nullptr;
  const auto id = edit->id();
  if (!id) return nullptr;
  auto port = std::make_unique<mac_candidate::PreparedProductPort>(std::move(owner), std::move(edit));
  session = id;
  return port;
}

}  // namespace mozc::mac_trial
#endif
