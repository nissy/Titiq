// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_CLIENT_ADMITTED_PEER_H_
#define MOZC_CLIENT_ADMITTED_PEER_H_

#include <array>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>

#include "absl/strings/string_view.h"
#include "absl/time/time.h"

namespace mozc::mac_trial {
class SingleWire;
class LocalHarnessProof;
}  // namespace mozc::mac_trial
namespace mozc::client {

class Client;
class MacPeerAdmission;

// The source of these two observations differs. Transport code obtains the
// first from its already authenticated OS connection, never from the frame.
struct EndpointIdentity {
  uint64_t endpoint;
  uint32_t user;
  uint32_t audit_session;
  uint64_t process_version;
  bool signature_verified;
  bool operator==(const EndpointIdentity&) const = default;
};

struct PeerGeneration {
  uint32_t protocol;
  uint64_t generation;
  std::array<uint64_t, 2> hello_nonce;
  bool operator==(const PeerGeneration&) const = default;
};

struct PeerObservation {
  EndpointIdentity endpoint;
  PeerGeneration generation;
  bool operator==(const PeerObservation&) const = default;
};

struct PeerRequest {
  PeerGeneration generation;
  uint64_t sequence;
};

struct PeerReply {
  PeerObservation source;
  uint64_t sequence;
  std::string output;
};

// An already acquired endpoint. Observe cannot discover, launch, reconnect
// or send an edit. SendOnce has exactly one invocation boundary.
class FixedPeerChannel {
 public:
  virtual ~FixedPeerChannel() = default;
  virtual std::optional<PeerObservation> Observe() const = 0;
  virtual std::optional<PeerReply> SendOnce(const PeerRequest& request, absl::string_view bytes,
                                            absl::Duration timeout) = 0;
};

class AdmittedPeer final {
 public:
  AdmittedPeer(const AdmittedPeer&) = delete;
  AdmittedPeer& operator=(const AdmittedPeer&) = delete;

 private:
  friend class Client;
  friend class MacPeerAdmission;
  friend class mozc::mac_trial::SingleWire;
#if defined(__APPLE__) && defined(TITIQ_VERIFY_INSTANCE)
  friend class mozc::mac_trial::LocalHarnessProof;
#endif

  enum class Origin { kSystem, kFixture, kLocalHarness };
  enum class Receipt { kNotSent, kUnknown, kReply };

  // The candidate assembler can inspect the origin of existing proof. A
  // future system issuer must verify the OS peer before Admit(kSystem);
  // inspection never authenticates a caller or creates a proof.
  bool HasOrigin(Origin expected) const { return origin_ == expected; }

  static std::unique_ptr<AdmittedPeer> Admit(
      Origin origin, std::unique_ptr<FixedPeerChannel> channel,
      const PeerObservation& handshake, uint32_t expected_protocol, uint32_t expected_user,
      uint32_t expected_audit_session);

  AdmittedPeer(Origin origin, std::unique_ptr<FixedPeerChannel> channel, PeerObservation handshake);
  Receipt Exchange(absl::string_view bytes, std::string& output, absl::Duration timeout);

  const Origin origin_;
  std::unique_ptr<FixedPeerChannel> channel_;
  const PeerObservation handshake_;
  uint64_t last_sequence_ = 0;
};

}  // namespace mozc::client
#endif  // MOZC_CLIENT_ADMITTED_PEER_H_
