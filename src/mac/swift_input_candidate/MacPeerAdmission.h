// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#pragma once

#include "client/admitted_peer.h"

namespace mozc::client {

class MacPeerAdmission final {
 public:
  static bool IsSystem(const AdmittedPeer& peer) {
    return peer.HasOrigin(AdmittedPeer::Origin::kSystem);
  }

 private:
  // Build-only OS adapters. No caller or trusted release-spec issuer is
  // wired, and an inspected socket cannot be used to send or mint a peer.
  struct ReleaseSpec;
  class Control;
  class QuarantinedSocket;
  class CorrelatedSocket;
  class BoundarySnapshot;
};

}  // namespace mozc::client
