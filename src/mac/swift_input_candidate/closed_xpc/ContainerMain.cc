// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include <sysexits.h>

#include <string_view>

namespace mozc::client {
__attribute__((visibility("hidden")))
bool InspectClosedCandidateRelease(std::string_view outer_id, std::string_view pinned_team);
#if defined(TITIQ_CLOSED_HELPER_LISTENER) && defined(TITIQ_CLOSED_RELEASE_TEAM)
__attribute__((visibility("hidden")))
int RunClosedControlHello(std::string_view outer_id, std::string_view pinned_team);
#endif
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
  if (argc != 2) return EX_UNAVAILABLE;
  const std::string_view mode(argv[1]);
  constexpr std::string_view outer_id = TITIQ_QUOTE_VALUE(TITIQ_CLOSED_CONTAINER_ID);
  if (mode == "--inspect-release") {
    return mozc::client::InspectClosedCandidateRelease(outer_id, pinned_team)
               ? EX_OK : EX_UNAVAILABLE;
  }
#if defined(TITIQ_CLOSED_HELPER_LISTENER) && defined(TITIQ_CLOSED_RELEASE_TEAM)
#if defined(TITIQ_CLOSED_PREPARED_TRIAL)
  constexpr std::string_view manual_mode = "--check-fixed-mozc";
#else
  constexpr std::string_view manual_mode = "--check-control-hello";
#endif
  if (mode == manual_mode) {
    return mozc::client::RunClosedControlHello(outer_id, pinned_team);
  }
#endif
  return EX_UNAVAILABLE;
}
