// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_MAC_SWIFT_INPUT_CANDIDATE_MAC_PEER_IDENTITY_H_
#define MOZC_MAC_SWIFT_INPUT_CANDIDATE_MAC_PEER_IDENTITY_H_

#include <bsm/libbsm.h>
#include <mach/mach.h>
#include <unistd.h>
#include <xpc/xpc.h>

#include <optional>

namespace mozc::client::mac_peer {

struct Identity {
  uid_t user;
  au_asid_t login;
  pid_t pid;
};

inline std::optional<Identity> SelfIdentity() {
  audit_token_t token{};
  mach_msg_type_number_t size = TASK_AUDIT_TOKEN_COUNT;
  if (task_info(mach_task_self(), TASK_AUDIT_TOKEN,
                reinterpret_cast<task_info_t>(&token), &size) != KERN_SUCCESS ||
      size != TASK_AUDIT_TOKEN_COUNT) return std::nullopt;
  const Identity me{audit_token_to_euid(token), audit_token_to_asid(token),
                    audit_token_to_pid(token)};
  if (me.login <= 0 || me.pid != getpid() || me.user != geteuid()) return std::nullopt;
  return me;
}

// This supplements, but never substitutes for, the OS peer code requirement.
// The three XPC getters do not attest a PID version.
inline std::optional<Identity> SameLoginPeer(xpc_connection_t connection, Identity local) {
  const Identity peer{xpc_connection_get_euid(connection), xpc_connection_get_asid(connection),
                      xpc_connection_get_pid(connection)};
  if (peer.user != local.user || peer.login != local.login || peer.pid <= 0) return {};
  return peer;
}

}  // namespace mozc::client::mac_peer
#endif  // MOZC_MAC_SWIFT_INPUT_CANDIDATE_MAC_PEER_IDENTITY_H_
