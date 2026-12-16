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
    // xpc_main takes a function pointer (no context) and never returns.
    // Only this process's verified, fixed nested role may start it.
    static const auto release =
        Spec::FromCurrentBundle(outer_id, pinned_team, Spec::LocalRole::kHelper);
    if (!release || release->local_role != Spec::LocalRole::kHelper) return EX_UNAVAILABLE;
    xpc_main([](xpc_connection_t peer) {
      if (__builtin_available(macOS 12.0, *)) {
        // A peer from the OS listener may be cancelled without activation.
        // Configure its expected outer role before accepting any messages.
        if (xpc_connection_set_peer_code_signing_requirement(
                peer, release->peer_requirement.c_str()) == 0) {
          // This slice accepts no protocol messages. Reject the first
          // dictionary on its borrowed OS connection; never retain the peer
          // in its own handler or expose any descriptor or result.
          xpc_connection_set_event_handler(peer, ^(xpc_object_t event) {
            if (event && xpc_get_type(event) == XPC_TYPE_DICTIONARY) {
              if (auto sender = xpc_dictionary_get_remote_connection(event)) {
                xpc_connection_cancel(sender);
              }
            }
          });
          xpc_connection_activate(peer);
          return;
        }
      }
      xpc_connection_cancel(peer);
    });
  }
  return EX_UNAVAILABLE;
}

}  // namespace mozc::client
#endif  // TITIQ_CLOSED_RELEASE_TEAM
