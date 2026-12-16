// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_MAC_SWIFT_INPUT_CANDIDATE_MAC_PEER_RELEASE_SPEC_H_
#define MOZC_MAC_SWIFT_INPUT_CANDIDATE_MAC_PEER_RELEASE_SPEC_H_

#include <Security/Security.h>

#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <utility>

#include "ipc/protocol_version.h"
#include "mac/swift_input_candidate/MacPeerAdmission.h"

namespace mozc::client {

// Private nested type shared only by the release inspection and OS admission
// targets. The closed outer gets a verdict, never this object.
struct MacPeerAdmission::ReleaseSpec {
  const std::string peer_requirement;
  const uint32_t protocol = IPC_PROTOCOL_VERSION;

  // Retained result. The caller owns it.
  static SecRequirementRef ParseRequirement(std::string_view text);
  static std::optional<ReleaseSpec> FromCurrentBundle(std::string_view outer_id,
                                                      std::string_view pinned_team);

 private:
  explicit ReleaseSpec(std::string requirement) : peer_requirement(std::move(requirement)) {}
};

}  // namespace mozc::client

#endif  // MOZC_MAC_SWIFT_INPUT_CANDIDATE_MAC_PEER_RELEASE_SPEC_H_
