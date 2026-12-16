// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#if defined(TITIQ_CLOSED_RELEASE_TEAM)
#include "mac/swift_input_candidate/MacPeerIdentity.h"
#include "mac/swift_input_candidate/MacPeerReleaseSpec.h"
#if defined(TITIQ_CLOSED_PREPARED_TRIAL)
#include "mac/swift_input_candidate/closed_xpc/FixedMozcTrial.h"
#include "protocol/commands.pb.h"
#if !defined(TITIQ_CLOSED_HELLO_ACCEPTOR)
#include "client/prepared_reply_validation.h"
#include "mac/lifecycle_trial/OffscreenSdkHost.inc"
#import <Carbon/Carbon.h>
#endif
#endif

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
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <utility>

namespace mozc::client {
namespace {

using Clock = std::chrono::steady_clock;
using Deadline = Clock::time_point;
using Nonce = std::array<uint64_t, 2>;
enum class Kind : uint64_t {
  kHello = 1, kAck = 2, kProbe = 3, kProbeReply = 4,
#if defined(TITIQ_CLOSED_PREPARED_TRIAL)
  kFixedStep = 7, kFixedStepReply = 8,  // No fallback to the former boolean trial kinds.
#endif
};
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
  size_t fields = kind == Kind::kHello ? 4 : (kind == Kind::kAck ? 6 : 8);
#if defined(TITIQ_CLOSED_PREPARED_TRIAL)
  if (kind == Kind::kProbeReply || kind == Kind::kFixedStep) fields += 2;
  if (kind == Kind::kFixedStepReply) fields += 3;  // Next grant and the bounded actual Output.
#endif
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
                uint64_t generation, const Nonce& ticket, uint64_t sequence = 1) {
  WriteMessage(event, kind, protocol, hello);
  xpc_dictionary_set_uint64(event, "generation", generation);
  xpc_dictionary_set_uint64(event, "sequence", sequence);
  xpc_dictionary_set_uint64(event, "request_hi", ticket[0]);
  xpc_dictionary_set_uint64(event, "request_lo", ticket[1]);
}

std::optional<Nonce> ReadProbe(xpc_object_t event, Kind kind, uint32_t protocol,
                               const Nonce& hello, uint64_t generation, uint64_t sequence = 1) {
  if (ReadMessage(event, kind, protocol) != hello ||
      Number(event, "generation") != generation || Number(event, "sequence") != sequence) return {};
  const auto ticket = GetNonce(event, "request_hi", "request_lo");
  if (ticket == hello) return {};
  return ticket;
}

#if defined(TITIQ_CLOSED_PREPARED_TRIAL)
using mac_candidate::FixedStep;
constexpr size_t kMaxFixedReply = 4096;
constexpr uint64_t Step(FixedStep step) { return static_cast<uint64_t>(step); }

std::optional<Nonce> NewTicket(Nonce first, Nonce second, Nonce third) {
  Nonce nonce{};
  arc4random_buf(nonce.data(), sizeof(nonce));
  if (nonce == Nonce{} || nonce == first || nonce == second || nonce == third) return {};
  return nonce;
}

#if !defined(TITIQ_CLOSED_HELLO_ACCEPTOR)
struct FixedOffer {
  uint32_t protocol;
  uint64_t generation;
  Nonce hello, probe_ticket, grant;
  mac_peer::Identity bootstrap;
};
#endif

std::optional<Nonce> ReadGrant(xpc_object_t event) {
  return GetNonce(event, "grant_hi", "grant_lo");
}

void WriteGrant(xpc_object_t event, const Nonce& grant) {
  xpc_dictionary_set_uint64(event, "grant_hi", grant[0]);
  xpc_dictionary_set_uint64(event, "grant_lo", grant[1]);
}
#endif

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
// queue. The initial event handlers hold weak leases; an isolated one-shot
// temporarily owns only its actual pending request until reply or deadline.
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
  bool BeforeCutoff() const {
#if defined(TITIQ_CLOSED_PREPARED_TRIAL) && !defined(TITIQ_CLOSED_HELLO_ACCEPTOR)
    if (caller_retired_.load()) return false;
#endif
    return !closed_.load() && Clock::now() < expires_;
  }
  bool Live() const { return BeforeCutoff() && Get(Link::kNamed); }
  bool Drained() const {
    return !Get(Link::kNamed) && !Get(Link::kListener) && !Get(Link::kAnonymous);
  }

  void Invalid(Link link) {
    Set(link, nullptr);  // Final invalid event for this registered object.
    Close();
  }

  void Close(bool ack = false) {
    if (closed_.load()) return;
    const bool verified = ack && Live() && Get(Link::kAnonymous);
    closed_.store(true);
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
  Deadline Expires() const { return expires_; }
  bool offered = false;
  bool accepted = false;
  bool consumed = false;
#if defined(TITIQ_CLOSED_PREPARED_TRIAL) && defined(TITIQ_CLOSED_HELLO_ACCEPTOR)
  Nonce probe_ticket{};
  Nonce trial_grant{};
  uint64_t trial_sequence = Step(FixedStep::kOpen);
  std::shared_ptr<mac_candidate::FixedMozcTrial> trial_worker;
  dispatch_queue_t trial_queue = nullptr;
#elif defined(TITIQ_CLOSED_PREPARED_TRIAL)
  // Published only once on the serial reply queue, before signalling done_.
  std::optional<FixedOffer> fixed_offer;
  // Close the host/transport grant before queueing physical connection cancel.
  bool RetireLocally() { return !caller_retired_.exchange(true); }
  void OfferFixed(FixedOffer offer) {
    fixed_offer = std::move(offer);
    dispatch_semaphore_signal(done_);
  }
#endif

 private:
  static constexpr size_t Index(Link link) { return static_cast<size_t>(link); }
  const Deadline expires_;
  const dispatch_semaphore_t done_;
  xpc_connection_t peers_[3]{};
  dispatch_source_t timer_ = nullptr;
  std::atomic<bool> closed_{false};
  std::atomic<bool> passed_{false};
#if defined(TITIQ_CLOSED_PREPARED_TRIAL) && !defined(TITIQ_CLOSED_HELLO_ACCEPTOR)
  std::atomic<bool> caller_retired_{false};
#endif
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

#if defined(TITIQ_CLOSED_PREPARED_TRIAL)
void RunFixedRequest(const std::shared_ptr<Flight>& flight, dispatch_queue_t queue,
                     xpc_object_t event, uint32_t protocol, Nonce hello,
                     uint64_t generation, mac_peer::Identity bootstrap) {
  // SystemUtil/ConfigHandler remain process-wide. Only the first OPEN on
  // the one proven lease is ever allowed to start its worker.
  static bool opened = false;  // All requests share the signed helper's serial queue.
  const uint64_t seq = flight->trial_sequence;
  const auto ticket = ReadProbe(event, Kind::kFixedStep, protocol, hello, generation, seq);
  const auto grant = ticket ? ReadGrant(event) : std::nullopt;
  if (!flight->Live() || seq > Step(FixedStep::kDelete) ||
      !ticket || !grant || *grant != flight->trial_grant ||
      *ticket == flight->probe_ticket || *ticket == *grant) {
    flight->Close();
    return;
  }
  const auto reply = xpc_dictionary_create_reply(event);
  if (!reply || !flight->Live()) {
    flight->Close();
    return;
  }
  ++flight->trial_sequence;
  flight->trial_grant = {};  // No next request can run before the next actual reply.
  if (seq == Step(FixedStep::kOpen)) {
    if (opened) { flight->Close(); return; }
    opened = true;
    flight->trial_queue = dispatch_queue_create("titiq.fixed-mozc.evaluate", DISPATCH_QUEUE_SERIAL);
    if (!flight->trial_queue) { flight->Close(); return; }
    flight->trial_worker = std::make_shared<mac_candidate::FixedMozcTrial>();
  }
  const auto worker = flight->trial_worker;
  const std::weak_ptr<Flight> weak = flight;
  dispatch_async(flight->trial_queue, ^{
    const auto owner = weak.lock();
    if (!owner || !owner->BeforeCutoff()) return;
    commands::Output output;
    std::string bytes;
    const bool ok = worker->Evaluate(static_cast<FixedStep>(seq),
          [owner] { return owner->BeforeCutoff(); }, output) &&
        output.ByteSizeLong() <= kMaxFixedReply && output.SerializeToString(&bytes) && !bytes.empty();
    dispatch_async(queue, ^{
      if (auto lease = weak.lock()) {
        const auto data = lease->Get(Link::kAnonymous);
        if (!ok || !lease->Live() || !data || !SamePeer(data, bootstrap)) {
          lease->Close();
          return;
        }
        const auto next = NewTicket(hello, *ticket, *grant);
        if (!next || *next == lease->probe_ticket || !lease->Live()) {
          lease->Close();
          return;
        }
        // The new grant first exists on this actual reply. The terminal
        // receipt is uniformly shaped but its grant cannot open another step.
        if (seq < Step(FixedStep::kDelete)) lease->trial_grant = *next;
        WriteProbe(reply, Kind::kFixedStepReply, protocol, hello, generation, *ticket, seq);
        WriteGrant(reply, *next);
        xpc_dictionary_set_data(reply, "output", bytes.data(), bytes.size());
        if (lease->Live()) xpc_connection_send_message(data, reply);
        else lease->Close();
      }
    });
  });
}
#endif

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
    if (!owner->Live() || !data || !event || xpc_get_type(event) != XPC_TYPE_DICTIONARY ||
        xpc_dictionary_get_remote_connection(event) != data || !SamePeer(data, bootstrap)) {
      owner->Close();
      return;
    }
    if (owner->consumed) {
#if defined(TITIQ_CLOSED_PREPARED_TRIAL)
      RunFixedRequest(owner, queue, event, protocol, hello, generation, bootstrap);
#else
      owner->Close();
#endif
      return;
    }
    const auto ticket = ReadProbe(event, Kind::kProbe, protocol, hello, generation);
    if (!ticket) {
      owner->Close();
      return;
    }
    owner->consumed = true;  // Claim before producing anything, not on delivery.
#if defined(TITIQ_CLOSED_PREPARED_TRIAL)
    owner->probe_ticket = *ticket;
#endif
    const auto reply = xpc_dictionary_create_reply(event);
    if (!reply || !owner->Live()) {
      owner->Close();
      return;
    }
    WriteProbe(reply, Kind::kProbeReply, protocol, hello, generation, *ticket);
#if defined(TITIQ_CLOSED_PREPARED_TRIAL)
    const auto grant = NewTicket(hello, *ticket, {});
    if (!grant) { owner->Close(); return; }
    // First exposure: only in this signed anonymous reply context.
    owner->trial_grant = *grant;
    WriteGrant(reply, *grant);
#endif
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

#if defined(TITIQ_CLOSED_PREPARED_TRIAL)
struct FixedReply {
  explicit FixedReply(dispatch_semaphore_t done) : done(done) {}
  const dispatch_semaphore_t done;
  TQTrialDelivery delivery = TQTrialDeliveryUnknown;
  Nonce next{};
  commands::Output output;
};

class SignedFixedConnection final : public mac_candidate::Connection {
 public:
  SignedFixedConnection(std::shared_ptr<Flight> lease, dispatch_queue_t queue, FixedOffer offer)
      : lease_(std::move(lease)), queue_(queue), offer_(std::move(offer)) {}

  uint64_t Open() override {
    commands::Output out;
    if (next_ != FixedStep::kOpen ||
        Once(FixedStep::kOpen, out) != TQTrialDeliveryReply ||
        !out.has_consumed() || !out.consumed() || !out.status().has_activated() ||
        !out.status().activated() || !out.status().has_mode() ||
        out.status().mode() != commands::HIRAGANA || HasUnsupportedEffect(out) ||
        out.has_result() || out.has_preedit()) {
      Retire();
      return 0;
    }
    return id_ = out.id();
  }

  TQTrialDelivery Send(const commands::Input& input, commands::Output& output) override {
    output.Clear();
    const auto step = next_;
    const auto& key = input.key();
    const bool expected = (step == FixedStep::kLetter &&
                             key.has_key_code() && key.key_code() == 'a') ||
                          (step == FixedStep::kReturn &&
                             key.special_key() == commands::KeyEvent::ENTER);
    if (!expected || !id_ || input.id() != id_ || !input.unknown_fields().empty() ||
        input.type() != commands::Input::SEND_KEY || !input.has_key() ||
        !PlainKey(key, input.context())) {
      Retire();
      return TQTrialDeliveryNotSent;
    }
    commands::Output out;
    const auto delivery = Once(step, out);
    if (delivery != TQTrialDeliveryReply) return delivery;
    const bool expected_text = step == FixedStep::kLetter
        ? out.preedit().segment_size() == 1 && out.preedit().segment(0).value() == "あ"
        : out.result().value() == "あ";
    if (!out.consumed() || !MatchesPlainReply(key, out) || !expected_text ||
        !lease_->BeforeCutoff()) {
      Retire();
      return TQTrialDeliveryUnknown;
    }
    output.Swap(&out);  // Controller::exchange -> existing ReplyFacts; no separate text path.
    return TQTrialDeliveryReply;
  }

  bool Finish() {
    commands::Output out;
    if (!id_ || next_ != FixedStep::kDelete ||
        Once(FixedStep::kDelete, out) != TQTrialDeliveryReply ||
        HasUnsupportedEffect(out) || out.has_result() || out.has_preedit()) {
      Retire();
      return false;
    }
    Retire();
    return true;
  }

 private:
  void Retire() {
    if (!lease_->RetireLocally()) return;
    auto lease = lease_;
    dispatch_async(queue_, ^{ lease->Close(); });
  }

  // Used only by the isolated synchronous SDK adapter on its main thread.
  // XPC sends/callbacks and cancellation share the existing control queue;
  // the observation is read here only after the reply's semaphore wins.
  TQTrialDelivery Once(FixedStep op, commands::Output& output) {
    if (next_ != op || !lease_->BeforeCutoff()) {
      Retire();
      return TQTrialDeliveryNotSent;
    }
    const FixedOffer offer = offer_;
    const auto ticket = NewTicket(offer.hello, offer.probe_ticket, offer.grant);
    auto done = dispatch_semaphore_create(0);
    if (!ticket || !done) {
      Retire();
      return TQTrialDeliveryNotSent;
    }
    auto result = std::make_shared<FixedReply>(done);
    const auto lease = lease_;
    const auto queue = queue_;
    const auto id = id_;
    const uint64_t seq = Step(op);
    dispatch_async(queue, ^{
      const auto data = lease->Get(Link::kAnonymous);
      const auto request = xpc_dictionary_create(nullptr, nullptr, 0);
      if (!request || !lease->Live() || !data || !SamePeer(data, offer.bootstrap)) {
        result->delivery = TQTrialDeliveryNotSent;
        lease->Close();
        dispatch_semaphore_signal(result->done);
        return;
      }
      WriteProbe(request, Kind::kFixedStep, offer.protocol, offer.hello, offer.generation, *ticket, seq);
      WriteGrant(request, offer.grant);
      if (!lease->Live()) {
        result->delivery = TQTrialDeliveryNotSent;
        lease->Close();
        dispatch_semaphore_signal(result->done);
        return;
      }
      const std::weak_ptr<Flight> weak = lease;
      const void* identity = (__bridge const void*)data;
      xpc_connection_send_message_with_reply(data, request, queue, ^(xpc_object_t reply) {
        const auto observed = weak.lock();
        const auto peer = observed ? observed->Get(Link::kAnonymous) : nullptr;
        const bool exact = observed && observed->Live() && peer &&
            (__bridge const void*)peer == identity &&
            ReadProbe(reply, Kind::kFixedStepReply, offer.protocol, offer.hello, offer.generation, seq) == ticket &&
            SamePeer(peer, offer.bootstrap);
        const auto next = exact ? ReadGrant(reply) : std::nullopt;
        const auto value = next ? xpc_dictionary_get_value(reply, "output") : nullptr;
        if (next && *next != offer.hello && *next != offer.grant && *next != *ticket &&
            *next != offer.probe_ticket && value && xpc_get_type(value) == XPC_TYPE_DATA) {
          const auto size = xpc_data_get_length(value);
          if (size && size <= kMaxFixedReply &&
              result->output.ParseFromArray(xpc_data_get_bytes_ptr(value), static_cast<int>(size)) &&
              result->output.has_id() && result->output.id() != 0 &&
              (op == FixedStep::kOpen || result->output.id() == id) &&
              result->output.error_code() == commands::Output::SESSION_SUCCESS &&
              result->output.unknown_fields().empty() && observed->Live() &&
              SamePeer(peer, offer.bootstrap)) {
            result->next = *next;
            result->delivery = TQTrialDeliveryReply;
          }
        }
        if (result->delivery != TQTrialDeliveryReply) {
          result->output.Clear();
          if (observed) observed->Close();
        }
        dispatch_semaphore_signal(result->done);
      });
    });
    if (dispatch_semaphore_wait(done, DispatchDeadline(lease->Expires())) != 0 ||
        (result->delivery == TQTrialDeliveryReply && !lease->BeforeCutoff())) {
      Retire();
      return TQTrialDeliveryUnknown;  // Never retry an enqueued send after the deadline.
    }
    if (result->delivery != TQTrialDeliveryReply) {
      Retire();
      return result->delivery;
    }
    offer_.grant = result->next;
    next_ = static_cast<FixedStep>(seq + 1);
    output.Swap(&result->output);
    return TQTrialDeliveryReply;
  }

  const std::shared_ptr<Flight> lease_;
  const dispatch_queue_t queue_;
  FixedOffer offer_;
  FixedStep next_ = FixedStep::kOpen;
  uint64_t id_ = 0;
};

bool RunOffscreenKeys(const std::shared_ptr<Flight>& flight, dispatch_queue_t queue, FixedOffer offer) {
  @autoreleasepool {
    if (!NSThread.isMainThread || !flight->BeforeCutoff() ||
        !ProbeOwnApplicationPolicy().Confirmed()) return false;
    const auto current = [flight] {
      return flight->BeforeCutoff() && NSApp && !NSApp.active &&
          NSApp.activationPolicy == NSApplicationActivationPolicyProhibited;
    };
    if (!current()) return false;
    TQProbeText* field = [TQProbeText new];
    field.admissionCurrent = ^BOOL { return current(); };
    auto conn = std::make_unique<SignedFixedConnection>(flight, queue, std::move(offer));
    auto* prepared = conn.get();
    __attribute__((objc_precise_lifetime)) TQSwiftInputController* entry =
        [TQSwiftInputController isolatedControllerWithClient:field
          endpoint:std::move(conn) display:[TQNoEditorCandidateDrawing new]];
    if (!entry || entry.class != TQSwiftInputController.class || !current()) return false;
    [entry activateServer:field];
    const bool letter = current() && Key(entry, field, kVK_ANSI_A, @"a") &&
        field.markAttempts == 1 && !field.insertAttempts &&
        field.markedRange.length == 1 && [field.body isEqualToString:@"あ"];
    const bool entered = letter && current() && Key(entry, field, kVK_Return, @"\r") &&
        field.markAttempts == 1 && field.insertAttempts == 1 &&
        !field.markedRange.length && [field.body isEqualToString:@"あ"];
    [entry deactivateServer:field];
    // No destructor cleanup Request. The authenticated DELETE is a separate
    // final one-shot only after both genuine replies produce the expected SDK effects.
    return entered && !field.deniedMutations && current() && prepared->Finish();
  }
}
#endif

void ProbeAnonymous(const std::shared_ptr<Flight>& flight, dispatch_queue_t queue,
                    xpc_object_t reply, const std::string& expected_role, uint32_t protocol,
                    Nonce hello, mac_peer::Identity local) {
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
      const bool verified = owner->Live() && data &&
          ReadProbe(ack, Kind::kProbeReply, protocol, hello, *generation) == ticket &&
          SamePeer(data, *bootstrap);
#if defined(TITIQ_CLOSED_PREPARED_TRIAL)
      const auto grant = verified ? ReadGrant(ack) : std::nullopt;
      if (grant && *grant != hello && *grant != ticket) {
        owner->OfferFixed(FixedOffer{protocol, *generation, hello, ticket, *grant, *bootstrap});
      } else {
        owner->Close();
      }
#else
      owner->Close(verified);
#endif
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
#if defined(TITIQ_CLOSED_PREPARED_TRIAL)
  const bool success = flight->BeforeCutoff() && flight->fixed_offer &&
      RunOffscreenKeys(flight, queue, *flight->fixed_offer);
  dispatch_async(queue, ^{ flight->Close(); });
  return success ? EX_OK : EX_UNAVAILABLE;
#else
  return flight->Verified() ? EX_OK : EX_UNAVAILABLE;
#endif
}
#endif

}  // namespace mozc::client
#endif  // TITIQ_CLOSED_RELEASE_TEAM
