// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#if defined(TITIQ_CLOSED_RELEASE_TEAM)
#include "mac/swift_input_candidate/MacPeerIdentity.h"
#include "mac/swift_input_candidate/MacPeerReleaseSpec.h"

#include <dispatch/dispatch.h>
#include <sysexits.h>
#include <unistd.h>
#include <xpc/xpc.h>

#if !__has_feature(objc_arc) || !OS_OBJECT_USE_OBJC
#error "The isolated XPC probe needs ARC-owned OS objects."
#endif

#include <array>
#include <atomic>
#include <chrono>
#include <cstdlib>
#include <memory>
#include <optional>
#include <utility>

namespace mozc::client {
namespace {

using Clock = std::chrono::steady_clock;
using Deadline = Clock::time_point;
using Nonce = std::array<uint64_t, 2>;
enum class Kind : uint64_t { kHello = 1, kAck = 2, kProbe = 3, kProbeReply = 4 };
enum class Link : size_t { kNamed, kListener, kAnonymous };

bool Supported() {
  if (__builtin_available(macOS 12.0, *)) return true;
  return false;
}

std::optional<uint64_t> Number(xpc_object_t event, const char* name) {
  const auto value = xpc_dictionary_get_value(event, name);
  if (!value || xpc_get_type(value) != XPC_TYPE_UINT64) return {};
  return xpc_uint64_get_value(value);
}

std::optional<Nonce> GetNonce(xpc_object_t event, const char* hi_key, const char* lo_key) {
  const auto hi = Number(event, hi_key);
  const auto lo = Number(event, lo_key);
  if (!hi || !lo || (*hi == 0 && *lo == 0)) return {};
  return Nonce{*hi, *lo};
}

std::optional<Nonce> ReadMessage(xpc_object_t event, Kind kind, uint32_t protocol) {
  const size_t fields = kind == Kind::kHello ? 4 : (kind == Kind::kAck ? 6 : 8);
  if (!event || xpc_get_type(event) != XPC_TYPE_DICTIONARY ||
      xpc_dictionary_get_count(event) != fields ||
      Number(event, "kind") != static_cast<uint64_t>(kind) ||
      Number(event, "version") != protocol) return {};
  return GetNonce(event, "challenge_hi", "challenge_lo");
}

void WriteMessage(xpc_object_t event, Kind kind, uint32_t protocol, const Nonce& nonce) {
  xpc_dictionary_set_uint64(event, "kind", static_cast<uint64_t>(kind));
  xpc_dictionary_set_uint64(event, "version", protocol);
  xpc_dictionary_set_uint64(event, "challenge_hi", nonce[0]);
  xpc_dictionary_set_uint64(event, "challenge_lo", nonce[1]);
}

void WriteProbe(xpc_object_t event, Kind kind, uint32_t protocol, const Nonce& hello,
                uint64_t generation, const Nonce& ticket) {
  WriteMessage(event, kind, protocol, hello);
  xpc_dictionary_set_uint64(event, "generation", generation);
  xpc_dictionary_set_uint64(event, "sequence", 1);
  xpc_dictionary_set_uint64(event, "request_hi", ticket[0]);
  xpc_dictionary_set_uint64(event, "request_lo", ticket[1]);
}

std::optional<Nonce> ReadProbe(xpc_object_t event, Kind kind, uint32_t protocol,
                               const Nonce& hello, uint64_t generation) {
  if (ReadMessage(event, kind, protocol) != hello ||
      Number(event, "generation") != generation || Number(event, "sequence") != 1) return {};
  const auto ticket = GetNonce(event, "request_hi", "request_lo");
  if (ticket == hello) return {};
  return ticket;
}

bool ConfigurePeer(xpc_connection_t peer, const std::string& requirement) {
  if (__builtin_available(macOS 12.0, *)) {
    return xpc_connection_set_peer_code_signing_requirement(peer, requirement.c_str()) == 0;
  }
  return false;
}

// Supplemental liveness/identity facts, not a PID-version or the signing
// proof. Each connection still receives its own kernel-enforced requirement.
bool SamePeer(xpc_connection_t peer, mac_peer::Identity bootstrap) {
  const auto observed = mac_peer::SameLoginPeer(peer, bootstrap);
  return observed && observed->pid == bootstrap.pid;
}

dispatch_time_t DispatchDeadline(Deadline expires) {
  const auto left = std::chrono::duration_cast<std::chrono::nanoseconds>(expires - Clock::now());
  return left.count() <= 0 ? DISPATCH_TIME_NOW : dispatch_time(DISPATCH_TIME_NOW, left.count());
}

// Named bootstrap, helper listener and anonymous probe are one finite lease.
// All linked objects, the timer and every callback use one role-local serial
// queue. Callback blocks retain neither their peer nor their owning Flight.
class Flight : public std::enable_shared_from_this<Flight> {
 public:
  explicit Flight(Deadline expires, dispatch_semaphore_t done = nullptr)
      : expires_(expires), done_(done) {}

  bool Arm(xpc_connection_t peer, dispatch_queue_t queue) {
    auto timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT, queue);
    if (!timer) return false;
    Set(Link::kNamed, peer);
    timer_ = timer;
    const std::weak_ptr<Flight> weak = weak_from_this();
    dispatch_source_set_event_handler(timer_, ^{
      if (auto owner = weak.lock()) owner->Close();
    });
    dispatch_source_set_timer(timer_, DispatchDeadline(expires_), DISPATCH_TIME_FOREVER, 0);
    dispatch_activate(timer_);
    return true;
  }

  void Set(Link link, xpc_connection_t peer) { peers_[Index(link)] = peer; }
  xpc_connection_t Get(Link link) const { return peers_[Index(link)]; }
  bool Live() const { return !closed_ && Get(Link::kNamed) && Clock::now() < expires_; }
  bool Drained() const {
    return !Get(Link::kNamed) && !Get(Link::kListener) && !Get(Link::kAnonymous);
  }

  void Invalid(Link link) {
    Set(link, nullptr);  // Final invalid event for this registered object.
    Close();
  }

  void Close(bool ack = false) {
    if (closed_) return;
    const bool verified = ack && Live() && Get(Link::kAnonymous);
    closed_ = true;
    for (const auto peer : peers_) {
      if (peer) xpc_connection_cancel(peer);
    }
    dispatch_source_cancel(timer_);
    timer_ = nullptr;
    if (done_) {
      passed_.store(verified);
      dispatch_semaphore_signal(done_);
    }
  }

  bool Verified() const { return passed_.load() && Clock::now() < expires_; }
  bool offered = false;
  bool accepted = false;
  bool consumed = false;

 private:
  static constexpr size_t Index(Link link) { return static_cast<size_t>(link); }
  const Deadline expires_;
  const dispatch_semaphore_t done_;
  xpc_connection_t peers_[3]{};
  dispatch_source_t timer_ = nullptr;
  bool closed_ = false;
  std::atomic<bool> passed_{false};
};

#if defined(TITIQ_CLOSED_HELLO_ACCEPTOR)

std::shared_ptr<Flight>& Incoming() {
  static std::shared_ptr<Flight> slot;
  return slot;
}

void InvalidIncoming(const std::shared_ptr<Flight>& owner, Link link) {
  owner->Invalid(link);
  auto& slot = Incoming();
  if (slot == owner && owner->Drained()) slot.reset();
}

void AcceptAnonymous(const std::shared_ptr<Flight>& flight, xpc_connection_t peer,
                     dispatch_queue_t queue, const std::string& role,
                     mac_peer::Identity bootstrap, uint32_t protocol, Nonce hello,
                     uint64_t generation) {
  if (!flight->Live() || flight->accepted) {
    xpc_connection_cancel(peer);  // SDK exception for an inactive OS-accepted peer.
    return;
  }
  flight->accepted = true;  // Do not make the offer reusable after a bad peer.
  if (xpc_connection_get_name(peer) || !ConfigurePeer(peer, role)) {
    xpc_connection_cancel(peer);
    flight->Close();
    return;
  }
  const std::weak_ptr<Flight> weak = flight;
  xpc_connection_set_target_queue(peer, queue);
  xpc_connection_set_event_handler(peer, ^(xpc_object_t event) {
    const auto owner = weak.lock();
    if (!owner) return;
    if (event == XPC_ERROR_CONNECTION_INVALID) {
      InvalidIncoming(owner, Link::kAnonymous);
      return;
    }
    const auto data = owner->Get(Link::kAnonymous);
    if (!owner->Live() || !data || owner->consumed) {
      owner->Close();
      return;
    }
    const auto ticket = ReadProbe(event, Kind::kProbe, protocol, hello, generation);
    if (!ticket || xpc_dictionary_get_remote_connection(event) != data || !SamePeer(data, bootstrap)) {
      owner->Close();
      return;
    }
    owner->consumed = true;  // Claim before producing anything, not on delivery.
    const auto reply = xpc_dictionary_create_reply(event);
    if (!reply || !owner->Live()) {
      owner->Close();
      return;
    }
    WriteProbe(reply, Kind::kProbeReply, protocol, hello, generation, *ticket);
    if (!owner->Live()) {
      owner->Close();
      return;
    }
    xpc_connection_send_message(data, reply);  // Fixed non-editing result only.
  });
  if (!flight->Live()) {
    xpc_connection_cancel(peer);
    flight->Close();
    return;
  }
  flight->Set(Link::kAnonymous, peer);
  xpc_connection_activate(peer);
}

void OfferAnonymous(const std::shared_ptr<Flight>& flight, dispatch_queue_t queue,
                    const std::string& role, mac_peer::Identity bootstrap,
                    xpc_object_t reply, uint32_t protocol, Nonce hello) {
  uint64_t generation = 0;
  arc4random_buf(&generation, sizeof(generation));
  if (!generation || !flight->Live()) {
    flight->Close();
    return;
  }
  const std::weak_ptr<Flight> weak = flight;
  const std::string expected_role = role;
  auto listener = xpc_connection_create(nullptr, queue);
  if (!listener) {
    flight->Close();
    return;
  }
  // The listener is still undisclosed: the next operations cannot fallibly
  // abandon a created inactive connection. Only OS accepted connections
  // can arrive here, and each has its own signing requirement before use.
  xpc_connection_set_event_handler(listener, ^(xpc_object_t event) {
    const auto owner = weak.lock();
    if (event == XPC_ERROR_CONNECTION_INVALID) {
      if (owner) InvalidIncoming(owner, Link::kListener);
      return;
    }
    if (!event || xpc_get_type(event) != XPC_TYPE_CONNECTION) {
      if (owner) owner->Close();
      return;
    }
    xpc_connection_t accepted = (xpc_connection_t)event;
    if (!owner) {
      xpc_connection_cancel(accepted);
      return;
    }
    AcceptAnonymous(owner, accepted, queue, expected_role, bootstrap, protocol, hello, generation);
  });
  flight->Set(Link::kListener, listener);
  xpc_connection_activate(listener);
  if (!flight->Live()) {
    flight->Close();
    return;
  }
  // The endpoint handle can be copied, but the server's single accepted
  // connection and the serial one-probe claim make the offer one-use.
  const auto endpoint = xpc_endpoint_create(listener);
  if (!endpoint || !flight->Live()) {
    flight->Close();
    return;
  }
  WriteMessage(reply, Kind::kAck, protocol, hello);
  xpc_dictionary_set_uint64(reply, "generation", generation);
  xpc_dictionary_set_value(reply, "endpoint", endpoint);
  if (flight->Live()) {
    xpc_connection_send_message(flight->Get(Link::kNamed), reply);
  } else {
    flight->Close();
  }
}

void ReceiveAccepted(xpc_connection_t peer, dispatch_queue_t queue,
                     const std::string& expected_role, uint32_t protocol,
                     mac_peer::Identity local, Deadline expires) {
  dispatch_sync(queue, ^{
    auto& slot = Incoming();
    if (slot || Clock::now() >= expires || xpc_connection_get_name(peer) ||
        !ConfigurePeer(peer, expected_role)) {
      xpc_connection_cancel(peer);
      return;
    }
    auto flight = std::make_shared<Flight>(expires);
    if (!flight->Arm(peer, queue)) {
      xpc_connection_cancel(peer);
      return;
    }
    if (!flight->Live()) {
      flight->Close();
      return;
    }
    const std::weak_ptr<Flight> weak = flight;
    xpc_connection_set_target_queue(peer, queue);
    xpc_connection_set_event_handler(peer, ^(xpc_object_t event) {
      const auto owner = weak.lock();
      if (!owner) return;
      if (event == XPC_ERROR_CONNECTION_INVALID) {
        InvalidIncoming(owner, Link::kNamed);
        return;
      }
      const auto hello = ReadMessage(event, Kind::kHello, protocol);
      if (!owner->Live() || owner->offered || !hello ||
          xpc_dictionary_get_remote_connection(event) != owner->Get(Link::kNamed)) {
        owner->Close();
        return;
      }
      const auto sender = mac_peer::SameLoginPeer(owner->Get(Link::kNamed), local);
      const auto reply = xpc_dictionary_create_reply(event);
      if (!sender || !reply || !owner->Live()) {
        owner->Close();
        return;
      }
      owner->offered = true;
      OfferAnonymous(owner, queue, expected_role, *sender, reply, protocol, *hello);
    });
    if (!flight->Live()) {
      flight->Close();
      return;
    }
    slot = flight;  // Release only after final invalid events for all owned links.
    xpc_connection_activate(peer);
  });
}

#else

void ProbeAnonymous(const std::shared_ptr<Flight>& flight, dispatch_queue_t queue,
                    xpc_object_t reply, const std::string& expected_role, uint32_t protocol,
                    const Nonce& hello, mac_peer::Identity local) {
  if (!flight->Live() || flight->offered || ReadMessage(reply, Kind::kAck, protocol) != hello) {
    flight->Close();
    return;
  }
  const auto bootstrap = mac_peer::SameLoginPeer(flight->Get(Link::kNamed), local);
  const auto generation = Number(reply, "generation");
  const auto endpoint = xpc_dictionary_get_value(reply, "endpoint");
  const auto request = xpc_dictionary_create(nullptr, nullptr, 0);
  Nonce ticket{};
  arc4random_buf(ticket.data(), sizeof(ticket));
  if (!bootstrap || !generation || !*generation || !endpoint ||
      xpc_get_type(endpoint) != XPC_TYPE_ENDPOINT || !request ||
      ticket == Nonce{} || ticket == hello || !flight->Live()) {
    flight->Close();
    return;
  }
  flight->offered = true;  // Consume this one signed reply before any create.
  WriteProbe(request, Kind::kProbe, protocol, hello, *generation, ticket);
  __attribute__((objc_precise_lifetime)) xpc_connection_t const anonymous =
      xpc_connection_create_from_endpoint((xpc_endpoint_t)endpoint);
  if (!anonymous) {
    flight->Close();
    return;
  }
  if (xpc_connection_get_name(anonymous) || !ConfigurePeer(anonymous, expected_role)) {
    // Dedicated CLI only. Do not unwind and release a created inactive
    // connection, and never activate a misconfigured probe for cleanup.
    std::_Exit(EX_UNAVAILABLE);
  }
  const std::weak_ptr<Flight> weak = flight;
  xpc_connection_set_target_queue(anonymous, queue);
  xpc_connection_set_event_handler(anonymous, ^(xpc_object_t event) {
    if (auto owner = weak.lock()) {
      if (event == XPC_ERROR_CONNECTION_INVALID) owner->Invalid(Link::kAnonymous);
      else owner->Close();
    }
  });
  if (!flight->Live()) std::_Exit(EX_UNAVAILABLE);
  flight->Set(Link::kAnonymous, anonymous);
  xpc_connection_activate(anonymous);
  if (!flight->Live()) {
    flight->Close();
    return;
  }
  xpc_connection_send_message_with_reply(anonymous, request, queue, ^(xpc_object_t ack) {
    if (auto owner = weak.lock()) {
      const auto data = owner->Get(Link::kAnonymous);
      owner->Close(owner->Live() && data &&
                   ReadProbe(ack, Kind::kProbeReply, protocol, hello, *generation) == ticket &&
                   SamePeer(data, *bootstrap));
    }
  });
}

#endif
}  // namespace

#if defined(TITIQ_CLOSED_HELLO_ACCEPTOR)
__attribute__((visibility("hidden")))
int RunClosedHelperListener(std::string_view outer_id, std::string_view pinned_team) {
  using Spec = MacPeerAdmission::ReleaseSpec;
  if (!Supported()) return EX_UNAVAILABLE;
  static const auto release =
      Spec::FromCurrentBundle(outer_id, pinned_team, Spec::LocalRole::kHelper);
  if (!release || release->local_role != Spec::LocalRole::kHelper) return EX_UNAVAILABLE;
  static const auto local = mac_peer::SelfIdentity();
  if (!local) return EX_UNAVAILABLE;
  static const auto queue =
      dispatch_queue_create("titiq.closed-hello.accepted", DISPATCH_QUEUE_SERIAL);
  if (!queue) return EX_UNAVAILABLE;
  xpc_main([](xpc_connection_t peer) {
    ReceiveAccepted(peer, queue, release->peer_requirement, release->protocol, *local,
                    Clock::now() + Spec::kPreparationLimit);
  });
}
#else
__attribute__((visibility("hidden")))
int RunClosedControlHello(std::string_view outer_id, std::string_view pinned_team) {
  using Spec = MacPeerAdmission::ReleaseSpec;
  if (!Supported()) return EX_UNAVAILABLE;
  const auto release = Spec::FromCurrentBundle(outer_id, pinned_team, Spec::LocalRole::kOuter);
  if (!release || release->local_role != Spec::LocalRole::kOuter) return EX_UNAVAILABLE;
  const auto local = mac_peer::SelfIdentity();
  if (!local) return EX_UNAVAILABLE;
  const auto queue =
      dispatch_queue_create("titiq.closed-hello.outgoing", DISPATCH_QUEUE_SERIAL);
  const auto done = dispatch_semaphore_create(0);
  const auto hello = xpc_dictionary_create(nullptr, nullptr, 0);
  if (!queue || !done || !hello) return EX_UNAVAILABLE;
  Nonce nonce{};
  arc4random_buf(nonce.data(), sizeof(nonce));
  if (nonce == Nonce{}) return EX_UNAVAILABLE;
  WriteMessage(hello, Kind::kHello, release->protocol, nonce);
  const auto expires = Clock::now() + Spec::kPreparationLimit;
  const auto service = Spec::HelperId(outer_id);
  auto flight = std::make_shared<Flight>(expires, done);
  // Named transport is source of the one offer, never the probe transport.
  __attribute__((objc_precise_lifetime)) xpc_connection_t const outgoing =
      xpc_connection_create(service.c_str(), queue);
  if (!outgoing) return EX_UNAVAILABLE;
  const auto name = xpc_connection_get_name(outgoing);
  if (!name || service != name || !ConfigurePeer(outgoing, release->peer_requirement)) {
    std::_Exit(EX_UNAVAILABLE);  // Dedicated CLI, no ARC unwind of an inactive connection.
  }
  const std::weak_ptr<Flight> weak = flight;
  const auto protocol = release->protocol;
  const std::string expected_role = release->peer_requirement;
  dispatch_sync(queue, ^{
    if (!flight->Arm(outgoing, queue) || !flight->Live()) std::_Exit(EX_UNAVAILABLE);
    xpc_connection_set_event_handler(outgoing, ^(xpc_object_t event) {
      if (auto owner = weak.lock()) {
        if (event == XPC_ERROR_CONNECTION_INVALID) owner->Invalid(Link::kNamed);
        else owner->Close();
      }
    });
    if (!flight->Live()) std::_Exit(EX_UNAVAILABLE);
    xpc_connection_activate(outgoing);
    if (!flight->Live()) {
      flight->Close();
      return;
    }
    xpc_connection_send_message_with_reply(outgoing, hello, queue, ^(xpc_object_t ack) {
      if (auto owner = weak.lock()) {
        ProbeAnonymous(owner, queue, ack, expected_role, protocol, nonce, *local);
      }
    });
  });
  if (dispatch_semaphore_wait(done, DispatchDeadline(expires)) != 0) {
    dispatch_async(queue, ^{ flight->Close(); });
    return EX_UNAVAILABLE;
  }
  return flight->Verified() ? EX_OK : EX_UNAVAILABLE;
}
#endif

}  // namespace mozc::client
#endif  // TITIQ_CLOSED_RELEASE_TEAM
