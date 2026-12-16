// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_MAC_SWIFT_INPUT_CANDIDATE_MAC_PEER_RELEASE_SPEC_H_
#define MOZC_MAC_SWIFT_INPUT_CANDIDATE_MAC_PEER_RELEASE_SPEC_H_

#include <Security/Security.h>

#include <chrono>
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <utility>

#include "ipc/protocol_version.h"
#include "mac/swift_input_candidate/MacPeerAdmission.h"

namespace mozc::client {

// Private nested proof used by release inspection, the manual helper and OS
// admission. Neither executable entry receives or exports the object.
struct MacPeerAdmission::ReleaseSpec {
  enum class LocalRole { kOuter, kHelper };
  const LocalRole local_role;
  const std::string peer_requirement;
  const uint32_t protocol = IPC_PROTOCOL_VERSION;
  static constexpr auto kPreparationLimit = std::chrono::seconds(4);
  static std::string HelperId(std::string_view outer_id) {
    return std::string(outer_id) + ".Converter";
  }

  // Retained result. The caller owns it.
  static SecRequirementRef ParseRequirement(std::string_view text);
  static std::optional<ReleaseSpec> FromCurrentBundle(std::string_view outer_id,
                                                      std::string_view pinned_team,
                                                      LocalRole local_role);

 private:
  ReleaseSpec(LocalRole role, std::string requirement)
      : local_role(role), peer_requirement(std::move(requirement)) {}
};

}  // namespace mozc::client

#endif  // MOZC_MAC_SWIFT_INPUT_CANDIDATE_MAC_PEER_RELEASE_SPEC_H_
