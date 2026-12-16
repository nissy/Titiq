// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#pragma once

#include <cstdint>
#include <memory>

#include "client/client.h"
#include "mac/swift_input_candidate/Controller.h"

namespace mozc::mac_candidate {

// Consumes an existing system admission, without discovering or starting a
// peer. Missing and harness admissions produce no port and open no session.
std::unique_ptr<Connection> MakeProductPort(
    std::unique_ptr<client::AdmittedPeer> peer);

}  // namespace mozc::mac_candidate

#if defined(__APPLE__) && defined(TITIQ_VERIFY_INSTANCE)
namespace mozc::mac_trial {

// The real private-FD verifier only. This does not mint system admission
// and has no callable production entry point.
class LocalHarnessProof {
 public:
  static std::unique_ptr<client::AdmittedPeer> Mint(
      std::unique_ptr<client::FixedPeerChannel> channel, const client::PeerObservation& proof);

  // Opens once with the existing local origin; thereafter the same concrete
  // product adapter owns both halves of the issued edit until destruction.
  static std::unique_ptr<mac_candidate::Connection> OpenPreparedPort(
      std::unique_ptr<client::Client> owner, std::unique_ptr<client::AdmittedPeer> peer,
      client::Client::EditDelivery& delivery, uint64_t& session);
};

}  // namespace mozc::mac_trial
#endif
