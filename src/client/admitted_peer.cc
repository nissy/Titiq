// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "client/admitted_peer.h"

#include <limits>
#include <utility>

namespace mozc::client {

std::unique_ptr<AdmittedPeer> AdmittedPeer::Admit(
    Origin origin, std::unique_ptr<FixedPeerChannel> channel, const PeerObservation& handshake,
    uint32_t expected_protocol, uint32_t expected_user, uint32_t expected_audit_session) {
  const auto& endpoint = handshake.endpoint;
  const auto& generation = handshake.generation;
  if (!channel || !endpoint.signature_verified || endpoint.endpoint == 0 ||
      endpoint.process_version == 0 || endpoint.user != expected_user ||
      endpoint.audit_session != expected_audit_session || expected_audit_session == 0 ||
      generation.protocol != expected_protocol || generation.generation == 0 ||
      generation.hello_nonce == std::array<uint64_t, 2>{}) {
    return nullptr;
  }
  if (channel->Observe() != handshake) return nullptr;
  return std::unique_ptr<AdmittedPeer>(new AdmittedPeer(origin, std::move(channel), handshake));
}

AdmittedPeer::AdmittedPeer(Origin origin, std::unique_ptr<FixedPeerChannel> channel,
                           PeerObservation handshake)
    : origin_(origin), channel_(std::move(channel)), handshake_(std::move(handshake)) {}

AdmittedPeer::Receipt AdmittedPeer::Exchange(absl::string_view bytes, std::string& output,
                                             absl::Duration timeout) {
  output.clear();
  if (!channel_ || last_sequence_ == std::numeric_limits<uint64_t>::max() ||
      channel_->Observe() != handshake_) {
    channel_.reset();
    return Receipt::kNotSent;
  }
  const PeerRequest request{handshake_.generation, ++last_sequence_};
  auto response = channel_->SendOnce(request, bytes, timeout);
  if (!response || response->source != handshake_ || response->sequence != request.sequence) {
    channel_.reset();
    return Receipt::kUnknown;
  }
  output = std::move(response->output);
  return Receipt::kReply;
}

}  // namespace mozc::client
