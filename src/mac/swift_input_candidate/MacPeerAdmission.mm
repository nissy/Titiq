// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "mac/swift_input_candidate/MacPeerReleaseSpec.h"

#include <Security/Security.h>
#include <bsm/libbsm.h>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#include <xpc/xpc.h>

#include <array>
#include <cerrno>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <type_traits>
#include <utility>

#include "ipc/fixed_peer_frame.h"
#include "ipc/fixed_peer_socket_io.h"

namespace mozc::client {
namespace {

namespace wire = ipc::fixed_peer_wire;
using Monotonic = wire::Clock;
constexpr auto kPreparationLimit = std::chrono::seconds(4);

enum class AdmissionStage {
  kControlArmed, kAuthenticatedControlHello, kCorrelatedSameSocketHello,
  kMissingReleaseSpec, kUnsupportedOS, kControlConfiguration, kControlAuthentication,
  kHandshake, kChallengeExpired, kUserSession, kInvalidDescriptor, kPeerToken, kDynamicSignature,
  kBoundaryDataWaiting, kBoundaryPeerClosed, kBoundaryObservationFailed, kBoundaryNoDataNow,
};

constexpr AdmissionStage ClassifyPeek(ssize_t bytes, int error) {
  if (bytes > 0) return AdmissionStage::kBoundaryDataWaiting;
  if (bytes == 0) return AdmissionStage::kBoundaryPeerClosed;
  if (bytes == -1 && (error == EAGAIN || error == EWOULDBLOCK)) {
    return AdmissionStage::kBoundaryNoDataNow;
  }
  return AdmissionStage::kBoundaryObservationFailed;
}

// These check facts, not stream/exchange success, and never use payload data:
// excess, immediate EOF, unknown error, and the transient empty snapshot.
static_assert(ClassifyPeek(1, 0) == AdmissionStage::kBoundaryDataWaiting);
static_assert(ClassifyPeek(0, 0) == AdmissionStage::kBoundaryPeerClosed);
static_assert(ClassifyPeek(-1, EINTR) == AdmissionStage::kBoundaryObservationFailed);
static_assert(ClassifyPeek(-1, EAGAIN) == AdmissionStage::kBoundaryNoDataNow);
static_assert(ClassifyPeek(-1, EWOULDBLOCK) == AdmissionStage::kBoundaryNoDataNow);

struct CfRelease {
  void operator()(CFTypeRef value) const { CFRelease(value); }
};
template <typename T>
using ScopedCF = std::unique_ptr<std::remove_pointer_t<T>, CfRelease>;

struct Identity {
  uid_t user;
  au_asid_t login;
  pid_t pid;
};

std::optional<Identity> SelfIdentity() {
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

std::optional<uint64_t> Number(xpc_object_t event, const char* key) {
  xpc_object_t value = xpc_dictionary_get_value(event, key);
  if (!value || xpc_get_type(value) != XPC_TYPE_UINT64) return std::nullopt;
  return xpc_uint64_get_value(value);
}

std::optional<audit_token_t> PeerToken(int fd) {
  struct sockaddr_storage address{};
  socklen_t address_size = sizeof(address);
  if (getpeername(fd, reinterpret_cast<sockaddr*>(&address), &address_size) != 0 ||
      address_size < offsetof(sockaddr_storage, ss_family) + sizeof(address.ss_family) ||
      address.ss_family != AF_UNIX) return std::nullopt;
  int type = 0;
  socklen_t size = sizeof(type);
  if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size) != 0 ||
      size != sizeof(type) || type != SOCK_STREAM) return std::nullopt;
  audit_token_t token{};
  size = sizeof(token);
  if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) != 0 ||
      size != sizeof(token)) return std::nullopt;
  return token;
}

struct SocketNode {
  dev_t device;
  ino_t inode;
  bool operator==(const SocketNode&) const = default;
};

std::optional<SocketNode> ReadSocketNode(int fd) {
  struct stat status{};
  if (fstat(fd, &status) != 0 || !S_ISSOCK(status.st_mode)) return std::nullopt;
  return SocketNode{status.st_dev, status.st_ino};
}

bool SamePeerAndSocket(int fd, SocketNode expected, const audit_token_t& token) {
  const auto current = PeerToken(fd);
  return current && std::memcmp(&token, &*current, sizeof(token)) == 0 &&
         ReadSocketNode(fd) == expected;
}

bool MatchesRole(audit_token_t token, SecRequirementRef requirement) {
  ScopedCF<CFDataRef> audit(CFDataCreate(nullptr, reinterpret_cast<const UInt8*>(&token),
                                       sizeof(token)));
  if (!audit) return false;
  const void* keys[] = {kSecGuestAttributeAudit};
  const void* values[] = {audit.get()};
  ScopedCF<CFDictionaryRef> attributes(CFDictionaryCreate(
      nullptr, keys, values, 1, &kCFTypeDictionaryKeyCallBacks,
      &kCFTypeDictionaryValueCallBacks));
  if (!attributes) return false;
  SecCodeRef guest = nullptr;
  const auto status = SecCodeCopyGuestWithAttributes(
      nullptr, attributes.get(), kSecCSDefaultFlags, &guest);
  ScopedCF<SecCodeRef> owned_guest(guest);
  return status == errSecSuccess && owned_guest &&
      SecCodeCheckValidity(owned_guest.get(), kSecCSNoNetworkAccess, requirement) == errSecSuccess;
}

}  // namespace

class MacPeerAdmission::QuarantinedSocket {
 public:
  QuarantinedSocket(const QuarantinedSocket&) = delete;
  QuarantinedSocket& operator=(const QuarantinedSocket&) = delete;
  ~QuarantinedSocket() { if (fd_ >= 0) close(fd_); }

 private:
  friend class Control;
  explicit QuarantinedSocket(int fd) : fd_(fd) {}
  const int fd_;
  // No descriptor release, key transport, or conversion to AdmittedPeer.
};

// This owns the actual inspected descriptor and its control transaction.
// It is a non-editing proof only: no method can extract the descriptor,
// build a channel, enable a Session, or mint system admission.
class MacPeerAdmission::CorrelatedSocket {
 public:
  ~CorrelatedSocket() = default;

 private:
  friend class Control;
  CorrelatedSocket(std::unique_ptr<QuarantinedSocket> socket,
                   std::shared_ptr<Control> control, PeerGeneration generation,
                   audit_token_t peer, SocketNode node)
      : control_(std::move(control)), socket_(std::move(socket)),
        generation_(generation), peer_(peer), node_(node) {}

  std::shared_ptr<Control> control_;
  std::unique_ptr<QuarantinedSocket> socket_;
  const PeerGeneration generation_;
  const audit_token_t peer_;
  const SocketNode node_;
};

// This owns the consumed non-editing receipt. It is evidence that there
// was no readable data at one observation, not a Prepared editing grant.
class MacPeerAdmission::BoundarySnapshot {
 public:
  ~BoundarySnapshot() = default;

 private:
  friend class Control;
  explicit BoundarySnapshot(std::unique_ptr<CorrelatedSocket> receipt)
      : receipt_(std::move(receipt)) {}

  std::unique_ptr<CorrelatedSocket> receipt_;
};

class MacPeerAdmission::Control : public std::enable_shared_from_this<Control> {
 public:
  // Builds only the receive-side policy. The supplied connection must be an
  // unused owned connection; this method never creates, activates or resumes it.
  static std::shared_ptr<Control> Arm(xpc_connection_t connection,
                                      const ReleaseSpec* spec,
                                      const std::array<uint64_t, 2>& nonce,
                                      Monotonic::time_point expires, AdmissionStage& stage);
  ~Control() { xpc_connection_cancel(connection_); }

 private:
  struct Hello {
    Identity sender;
    PeerGeneration generation;
    std::unique_ptr<QuarantinedSocket> socket;
  };
  // The accepted event is the only source of the descriptor. These consume
  // it and the resulting receipt, respectively; neither exports an fd.
  std::unique_ptr<CorrelatedSocket> CorrelateSameSocketHello(AdmissionStage& stage);
  std::unique_ptr<BoundarySnapshot> TakeBoundarySnapshot(
      std::unique_ptr<CorrelatedSocket> receipt, AdmissionStage& stage);
  Control(xpc_connection_t connection, ScopedCF<SecRequirementRef> requirement,
          Identity local, uint32_t protocol, std::array<uint64_t, 2> nonce,
          Monotonic::time_point expires)
      : connection_(connection), requirement_(std::move(requirement)), local_(local),
        protocol_(protocol), nonce_(nonce), expires_(expires) {}
  void Receive(xpc_object_t event);
  bool ControlIsLiveLocked(AdmissionStage& stage) const {
    if (invalidated_) {
      stage = AdmissionStage::kControlAuthentication;
      return false;
    }
    if (Monotonic::now() >= expires_) {
      stage = AdmissionStage::kChallengeExpired;
      return false;
    }
    return true;
  }

  bool ControlIsLive(AdmissionStage& stage) {
    std::lock_guard lock(mutex_);
    return ControlIsLiveLocked(stage);
  }
  bool RevalidateSignedSocket(int fd, SocketNode expected,
                              const audit_token_t& token, AdmissionStage& stage) {
    if (!ControlIsLive(stage)) return false;
    stage = AdmissionStage::kPeerToken;
    if (!SamePeerAndSocket(fd, expected, token)) return false;
    stage = AdmissionStage::kDynamicSignature;
    if (!MatchesRole(token, requirement_.get())) return false;
    stage = AdmissionStage::kPeerToken;
    return SamePeerAndSocket(fd, expected, token) && ControlIsLive(stage);
  }

  const xpc_connection_t connection_;
  const ScopedCF<SecRequirementRef> requirement_;
  const Identity local_;
  const uint32_t protocol_;
  const std::array<uint64_t, 2> nonce_;
  const Monotonic::time_point expires_;
  std::mutex mutex_;
  std::optional<Hello> hello_;
  AdmissionStage control_status_ = AdmissionStage::kControlAuthentication;
  bool consumed_ = false;
  bool event_seen_ = false;
  bool invalidated_ = false;
};

std::shared_ptr<MacPeerAdmission::Control> MacPeerAdmission::Control::Arm(
    xpc_connection_t connection, const ReleaseSpec* spec,
    const std::array<uint64_t, 2>& nonce, Monotonic::time_point expires, AdmissionStage& stage) {
  stage = AdmissionStage::kMissingReleaseSpec;
  if (!spec || spec->local_role != ReleaseSpec::LocalRole::kOuter || !spec->protocol ||
      spec->peer_requirement.empty() ||
      spec->peer_requirement.size() > 4096 ||
      spec->peer_requirement.find('\0') != std::string::npos) return {};
  stage = AdmissionStage::kControlConfiguration;
  if (!connection || xpc_connection_get_name(connection) ||
      nonce == std::array<uint64_t, 2>{}) return {};
  const auto started = Monotonic::now();
  if (started >= expires || expires > started + kPreparationLimit) {
    stage = AdmissionStage::kChallengeExpired;
    return {};
  }
  const auto local = SelfIdentity();
  if (!local) { stage = AdmissionStage::kUserSession; return {}; }
  const auto& text = spec->peer_requirement;
  ScopedCF<SecRequirementRef> requirement(ReleaseSpec::ParseRequirement(text));
  if (!requirement) return {};
  if (__builtin_available(macOS 12.0, *)) {
    if (xpc_connection_set_peer_code_signing_requirement(connection, text.c_str()) != 0) return {};
  } else {
    stage = AdmissionStage::kUnsupportedOS;
    return {};
  }
  auto control = std::shared_ptr<Control>(
      new Control(connection, std::move(requirement), *local, spec->protocol, nonce, expires));
  const std::weak_ptr<Control> weak = control;
  xpc_connection_set_event_handler(connection, ^(xpc_object_t event) {
    if (auto owned = weak.lock()) owned->Receive(event);
  });
  // This means the verifier is configured. No peer is authenticated yet.
  stage = AdmissionStage::kControlArmed;
  return control;
}

void MacPeerAdmission::Control::Receive(xpc_object_t event) {
  std::unique_lock lock(mutex_);
  if (std::exchange(event_seen_, true) || consumed_) {
    invalidated_ = true;  // A conflicting event or loss kills this control proof.
    control_status_ = AdmissionStage::kControlAuthentication;
    hello_.reset();
    return;
  }
  if (Monotonic::now() >= expires_) {
    control_status_ = AdmissionStage::kChallengeExpired;
    return;
  }
  if (!event || xpc_get_type(event) != XPC_TYPE_DICTIONARY) return;
  control_status_ = AdmissionStage::kHandshake;
  if (xpc_dictionary_get_count(event) != 5) return;
  const auto protocol = Number(event, "version");
  const auto generation = Number(event, "generation");
  const auto high = Number(event, "challenge_hi");
  const auto low = Number(event, "challenge_lo");
  if (protocol != protocol_ || !generation || !*generation ||
      high != nonce_[0] || low != nonce_[1]) return;
  const Identity peer{xpc_connection_get_euid(connection_), xpc_connection_get_asid(connection_),
                      xpc_connection_get_pid(connection_)};
  if (peer.user != local_.user || peer.login != local_.login || peer.pid <= 0) {
    control_status_ = AdmissionStage::kUserSession;
    return;
  }
  if (!ControlIsLiveLocked(control_status_)) return;
  // Duplicate exactly the FD boxed in the authenticated event; the event
  // itself is borrowed. Do not mutate a sender's open-file/socket options.
  const auto attachment = xpc_dictionary_get_value(event, "data_fd");
  control_status_ = AdmissionStage::kInvalidDescriptor;
  if (!attachment || xpc_get_type(attachment) != XPC_TYPE_FD) return;
  auto socket = std::unique_ptr<QuarantinedSocket>(new QuarantinedSocket(xpc_fd_dup(attachment)));
  const int flags = socket->fd_ < 0 ? -1 : fcntl(socket->fd_, F_GETFD);
  // Require CLOEXEC on the returned FD. This readback is not an atomic
  // inheritance guarantee for the duplication itself.
  if (flags < 0 || (flags & FD_CLOEXEC) == 0 || !ControlIsLiveLocked(control_status_)) return;
  hello_.emplace(Hello{peer, PeerGeneration{protocol_, *generation, nonce_}, std::move(socket)});
  control_status_ = AdmissionStage::kAuthenticatedControlHello;
  lock.unlock();

  // Leave XPC free to deliver invalidation while the bounded AF exchange
  // waits. The queue holds only a weak owner; until consumed, cancellation
  // or owner destruction drops the FD without waiting for this work.
  const std::weak_ptr<Control> weak = weak_from_this();
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    if (auto owner = weak.lock()) {
      AdmissionStage stage = AdmissionStage::kControlAuthentication;
      auto receipt = owner->CorrelateSameSocketHello(stage);
      if (receipt) {
        (void)owner->TakeBoundarySnapshot(std::move(receipt), stage);
      }
    }
  });
}

std::unique_ptr<MacPeerAdmission::CorrelatedSocket>
MacPeerAdmission::Control::CorrelateSameSocketHello(AdmissionStage& stage) {
  std::optional<Hello> hello;
  {
    std::lock_guard lock(mutex_);
    stage = AdmissionStage::kControlAuthentication;
    if (std::exchange(consumed_, true) || invalidated_) return {};
    hello = std::exchange(hello_, std::nullopt);
    if (!hello) {
      stage = control_status_;
      return {};
    }
  }
  if (Monotonic::now() >= expires_) { stage = AdmissionStage::kChallengeExpired; return {}; }
  stage = AdmissionStage::kInvalidDescriptor;
  auto owner = weak_from_this().lock();
  auto socket = std::move(hello->socket);
  if (!owner || !socket || socket->fd_ < 0) return {};
  const int fd = socket->fd_;
  const int flags = fcntl(fd, F_GETFD);
  const int io_flags = fcntl(fd, F_GETFL);
  int no_sigpipe = 0;
  socklen_t option_size = sizeof(no_sigpipe);
  const auto node = ReadSocketNode(fd);
  if (flags < 0 || (flags & FD_CLOEXEC) == 0 || io_flags < 0 ||
      (io_flags & O_NONBLOCK) == 0 ||
      getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &no_sigpipe, &option_size) != 0 ||
      option_size != sizeof(no_sigpipe) || no_sigpipe != 1 || !node) return {};
  stage = AdmissionStage::kPeerToken;
  const auto token = PeerToken(fd);
  if (!token || audit_token_to_pidversion(*token) <= 0) return {};
  const auto& sender = hello->sender;
  stage = AdmissionStage::kUserSession;
  if (audit_token_to_euid(*token) != sender.user || audit_token_to_asid(*token) != sender.login ||
      audit_token_to_pid(*token) != sender.pid) return {};
  if (!RevalidateSignedSocket(fd, *node, *token, stage)) return {};

  const wire::Challenge challenge{hello->generation.generation, hello->generation.hello_nonce};
  stage = AdmissionStage::kHandshake;
  if (!challenge.Valid()) return {};
  wire::Frame request = wire::Encode(wire::Kind::kHello, challenge, wire::kHandshakeSequence);
  wire::Frame ack{};
  // A duplicated descriptor still shares socket status with its sender.
  // Apply these protections on every syscall, even if the flags checked
  // above change after poll. A failed read cannot replay the consumed HELLO.
  if (!wire::TransferWithFlags(fd, request, true, expires_, MSG_DONTWAIT | MSG_NOSIGNAL) ||
      !wire::TransferWithFlags(fd, ack, false, expires_, MSG_DONTWAIT)) {
    ControlIsLive(stage);  // Report invalidation/expiry when independently observed.
    return {};
  }
  if (!ControlIsLive(stage) ||
      !wire::MatchesLiveAck(ack, challenge, Monotonic::now(), expires_)) return {};
  if (!RevalidateSignedSocket(fd, *node, *token, stage)) return {};

  std::lock_guard lock(mutex_);
  if (!ControlIsLiveLocked(stage)) return {};
  stage = AdmissionStage::kCorrelatedSameSocketHello;
  return std::unique_ptr<CorrelatedSocket>(new CorrelatedSocket(
      std::move(socket), std::move(owner), hello->generation, *token, *node));
}

std::unique_ptr<MacPeerAdmission::BoundarySnapshot>
MacPeerAdmission::Control::TakeBoundarySnapshot(
    std::unique_ptr<CorrelatedSocket> receipt, AdmissionStage& stage) {
  stage = AdmissionStage::kControlAuthentication;
  if (!receipt || receipt->control_.get() != this || !receipt->socket_) return {};
  const int fd = receipt->socket_->fd_;
  if (!RevalidateSignedSocket(fd, receipt->node_, receipt->peer_, stage)) return {};

  std::lock_guard lock(mutex_);
  if (!ControlIsLiveLocked(stage)) return {};
  uint8_t ignore;
  const ssize_t bytes = recv(fd, &ignore, 1, MSG_PEEK | MSG_DONTWAIT);
  stage = ClassifyPeek(bytes, bytes < 0 ? errno : 0);
  if (stage != AdmissionStage::kBoundaryNoDataNow || !ControlIsLiveLocked(stage)) return {};
  // EAGAIN is only an instantaneous no-data observation. It says nothing
  // about the cause of the next reply and cannot authorize an edit.
  return std::unique_ptr<BoundarySnapshot>(new BoundarySnapshot(std::move(receipt)));
}

}  // namespace mozc::client
