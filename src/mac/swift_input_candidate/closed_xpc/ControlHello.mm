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
enum class Kind : uint64_t { kHello = 1, kAck = 2 };

bool Supported() {
  if (__builtin_available(macOS 12.0, *)) return true;
  return false;
}

std::optional<Nonce> ReadMessage(xpc_object_t event, Kind kind, uint32_t protocol) {
  if (!event || xpc_get_type(event) != XPC_TYPE_DICTIONARY ||
      xpc_dictionary_get_count(event) != 4) return {};
  auto number = [event](const char* name) -> std::optional<uint64_t> {
    const auto value = xpc_dictionary_get_value(event, name);
    if (!value || xpc_get_type(value) != XPC_TYPE_UINT64) return {};
    return xpc_uint64_get_value(value);
  };
  if (number("kind") != static_cast<uint64_t>(kind) ||
      number("version") != protocol) return {};
  const auto hi = number("challenge_hi");
  const auto lo = number("challenge_lo");
  if (!hi || !lo || (*hi == 0 && *lo == 0)) return {};
  return Nonce{*hi, *lo};
}

void WriteMessage(xpc_object_t event, Kind kind, uint32_t protocol, const Nonce& nonce) {
  xpc_dictionary_set_uint64(event, "kind", static_cast<uint64_t>(kind));
  xpc_dictionary_set_uint64(event, "version", protocol);
  xpc_dictionary_set_uint64(event, "challenge_hi", nonce[0]);
  xpc_dictionary_set_uint64(event, "challenge_lo", nonce[1]);
}

bool ConfigurePeer(xpc_connection_t peer, const std::string& requirement) {
  if (__builtin_available(macOS 12.0, *)) {
    return xpc_connection_set_peer_code_signing_requirement(peer, requirement.c_str()) == 0;
  }
  return false;
}

dispatch_time_t DispatchDeadline(Deadline expires) {
  const auto left = std::chrono::duration_cast<std::chrono::nanoseconds>(expires - Clock::now());
  return left.count() <= 0 ? DISPATCH_TIME_NOW : dispatch_time(DISPATCH_TIME_NOW, left.count());
}

// One receive/event queue and an absolute deadline. The timer and handlers
// hold no owning reference to the flight or its XPC connection.
class Flight : public std::enable_shared_from_this<Flight> {
 public:
  explicit Flight(Deadline expires, dispatch_semaphore_t done = nullptr)
      : expires_(expires), done_(done) {}

  bool Arm(xpc_connection_t peer, dispatch_queue_t queue) {
    auto timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT, queue);
    if (!timer) return false;
    peer_ = peer;
    timer_ = timer;
    const std::weak_ptr<Flight> weak = weak_from_this();
    dispatch_source_set_event_handler(timer_, ^{
      if (auto current = weak.lock()) current->Close();
    });
    dispatch_source_set_timer(timer_, DispatchDeadline(expires_), DISPATCH_TIME_FOREVER, 0);
    dispatch_activate(timer_);
    return true;
  }

  // Except for ExternalCancel, only the flight's serial queue calls these.
  bool Live() const { return peer_ && !cancelled_.test() && Clock::now() < expires_; }
  xpc_connection_t Peer() const { return peer_; }

  void Close(bool ack = false) {
    if (!peer_) return;
    const bool verified = ack && Live();
    ExternalCancel(peer_);
    peer_ = nullptr;
    dispatch_source_cancel(timer_);
    timer_ = nullptr;
    if (done_) {
      ack_.store(verified);
      dispatch_semaphore_signal(done_);
    }
  }

  // The outgoing caller may hit its independent wait limit before the
  // queue runs the expiry handler. Do not renew or cancel a second time.
  void ExternalCancel(xpc_connection_t peer) {
    if (!cancelled_.test_and_set()) xpc_connection_cancel(peer);
  }

  bool Acknowledged() const { return ack_.load() && Clock::now() < expires_; }
  bool replied = false;  // Server serial queue only; set before sending.

 private:
  const Deadline expires_;
  const dispatch_semaphore_t done_;
  xpc_connection_t peer_ = nullptr;
  dispatch_source_t timer_ = nullptr;
  std::atomic_flag cancelled_{};
  std::atomic<bool> ack_{false};
};

#if defined(TITIQ_CLOSED_HELLO_ACCEPTOR)
std::shared_ptr<Flight>& Incoming() {
  static std::shared_ptr<Flight> slot;
  return slot;
}

// Only called with a real listener-delivered, still inactive connection.
// The same queue services the slot, timer, and every connection event.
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
      flight->Close();  // Still an inactive accepted connection.
      return;
    }
    slot = flight;  // One active/retiring peer, even while invalidation is pending.
    const std::weak_ptr<Flight> weak = flight;
    xpc_connection_set_target_queue(peer, queue);
    xpc_connection_set_event_handler(peer, ^(xpc_object_t event) {
      const auto held = weak.lock();
      if (!held) return;
      if (event == XPC_ERROR_CONNECTION_INVALID) {
        held->Close();
        auto& slot = Incoming();
        if (slot == held) slot.reset();
        return;
      }
      const auto nonce = ReadMessage(event, Kind::kHello, protocol);
      if (!held->Live() || held->replied || !nonce ||
          xpc_dictionary_get_remote_connection(event) != held->Peer() ||
          !mac_peer::SameLoginPeer(held->Peer(), local)) {
        held->Close();
        return;
      }
      const auto reply = xpc_dictionary_create_reply(event);
      if (!reply || !held->Live()) {
        held->Close();
        return;
      }
      WriteMessage(reply, Kind::kAck, protocol, *nonce);
      if (!held->Live()) {
        held->Close();
        return;
      }
      held->replied = true;
      // Do not cancel while the ACK is queued: only the outer's actual
      // receipt is success. Invalidation or the original timer closes it.
      xpc_connection_send_message(held->Peer(), reply);
    });
    if (!flight->Live()) {
      flight->Close();
      slot.reset();  // No active watcher will own an inactive peer.
      return;
    }
    xpc_connection_activate(peer);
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
  // Named, embedded service, not old Mach lookup or an accepted/anonymous
  // connection. Creation alone does not query the service namespace.
  // Keep the inactive object through each no-unwind failure exit. ARC's
  // ordinary local lifetime could otherwise end immediately after last use.
  __attribute__((objc_precise_lifetime)) xpc_connection_t const outgoing =
      xpc_connection_create(service.c_str(), queue);
  if (!outgoing) return EX_UNAVAILABLE;
  const auto name = xpc_connection_get_name(outgoing);
  if (!name || service != name || !ConfigurePeer(outgoing, release->peer_requirement)) {
    // The SDK forbids the last release of an inactive created connection.
    // This command exists only in the dedicated candidate CLI. _Exit does
    // not unwind its ARC scope; never activate a misconfigured connection.
    std::_Exit(EX_UNAVAILABLE);
  }
  const std::weak_ptr<Flight> weak = flight;
  const auto protocol = release->protocol;
  dispatch_sync(queue, ^{
    if (!flight->Arm(outgoing, queue) || !flight->Live()) std::_Exit(EX_UNAVAILABLE);
    xpc_connection_set_event_handler(outgoing, ^(xpc_object_t) {
      if (auto current = weak.lock()) current->Close();  // Error or unsolicited message.
    });
    if (!flight->Live()) std::_Exit(EX_UNAVAILABLE);
    xpc_connection_activate(outgoing);
    if (!flight->Live()) {
      flight->Close();
      return;
    }
    xpc_connection_send_message_with_reply(outgoing, hello, queue, ^(xpc_object_t reply) {
      if (auto current = weak.lock()) {
        current->Close(current->Live() &&
                       ReadMessage(reply, Kind::kAck, protocol) == nonce &&
                       mac_peer::SameLoginPeer(current->Peer(), *local).has_value());
      }
    });
  });
  if (dispatch_semaphore_wait(done, DispatchDeadline(expires)) != 0) {
    flight->ExternalCancel(outgoing);
    return EX_UNAVAILABLE;
  }
  return flight->Acknowledged() ? EX_OK : EX_UNAVAILABLE;
}
#endif

}  // namespace mozc::client
#endif  // TITIQ_CLOSED_RELEASE_TEAM
