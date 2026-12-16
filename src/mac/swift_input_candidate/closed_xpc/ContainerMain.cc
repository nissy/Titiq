// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include <sysexits.h>

#include <string_view>

namespace mozc::client {
__attribute__((visibility("hidden")))
bool InspectClosedCandidateRelease(std::string_view outer_id, std::string_view pinned_team);
}  // namespace mozc::client

#define TITIQ_QUOTE_VALUE_IMPL(value) #value
#define TITIQ_QUOTE_VALUE(value) TITIQ_QUOTE_VALUE_IMPL(value)

int main(int argc, char** argv) {
  // No CLI/environment-supplied trust identities. A separately approved
  // candidate build must explicitly supply its own independent Team pin.
#if defined(TITIQ_CLOSED_RELEASE_TEAM)
  constexpr std::string_view pinned_team = TITIQ_QUOTE_VALUE(TITIQ_CLOSED_RELEASE_TEAM);
#else
  constexpr std::string_view pinned_team{};
#endif
  if (argc != 2 || std::string_view(argv[1]) != "--inspect-release") return EX_UNAVAILABLE;
  return mozc::client::InspectClosedCandidateRelease(
      TITIQ_QUOTE_VALUE(TITIQ_CLOSED_CONTAINER_ID), pinned_team) ? EX_OK : EX_UNAVAILABLE;
}
