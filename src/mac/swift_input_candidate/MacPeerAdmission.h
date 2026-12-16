// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#pragma once

#include <string_view>

#include "client/admitted_peer.h"

namespace mozc::client {

class MacPeerAdmission final {
 public:
  static bool IsSystem(const AdmittedPeer& peer) {
    return peer.HasOrigin(AdmittedPeer::Origin::kSystem);
  }

 private:
  // The manual outer's read-only entry may observe a verdict, not take
  // ownership of the private ReleaseSpec or create a peer.
  friend bool InspectClosedCandidateRelease(std::string_view outer_id,
                                            std::string_view pinned_team)
      __attribute__((visibility("hidden")));
  // The opt-in inner may guard its own accepted listener peers, never an
  // outgoing connection, and does not hand the spec to its caller.
  friend int RunClosedHelperListener(std::string_view outer_id, std::string_view pinned_team)
      __attribute__((visibility("hidden")));
  // The opt-in outer performs one non-editing probe using only the fixed,
  // signed nested service. It does not export a connection or proof.
  friend int RunClosedControlHello(std::string_view outer_id, std::string_view pinned_team)
      __attribute__((visibility("hidden")));
  struct ReleaseSpec;
  class Control;
  class QuarantinedSocket;
  class CorrelatedSocket;
  class BoundarySnapshot;
};

}  // namespace mozc::client
