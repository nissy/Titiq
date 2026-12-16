// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#if defined(TITIQ_CLOSED_RELEASE_TEAM)
#include "mac/swift_input_candidate/MacPeerReleaseSpec.h"

#include <sysexits.h>
#include <xpc/xpc.h>

namespace mozc::client {

__attribute__((visibility("hidden")))
int RunClosedHelperListener(std::string_view outer_id, std::string_view pinned_team) {
  using Spec = MacPeerAdmission::ReleaseSpec;
  if (__builtin_available(macOS 12.0, *)) {
    // Only this process's verified, fixed nested role may start the listener.
    const auto release =
        Spec::FromCurrentBundle(outer_id, pinned_team, Spec::LocalRole::kHelper);
    if (!release || release->local_role != Spec::LocalRole::kHelper) return EX_UNAVAILABLE;
    xpc_main([](xpc_connection_t peer) {
      // There is no bounded HELLO exchange yet. Reject the listener's
      // borrowed peer before activation; XPC owns its disposal.
      xpc_connection_cancel(peer);
    });
  }
  return EX_UNAVAILABLE;
}

}  // namespace mozc::client
#endif  // TITIQ_CLOSED_RELEASE_TEAM
