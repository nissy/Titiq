// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "mac/swift_input_candidate/MacPeerAdmission.h"

#include <Security/Security.h>
#include <bsm/libbsm.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#include <xpc/xpc.h>

#include <array>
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

namespace mozc::client {
namespace {

using Monotonic = std::chrono::steady_clock;

enum class AdmissionStage {
  kControlArmed, kAuthenticatedControlHello, kAwaitingSameSocketHello, kMissingReleaseSpec, kUnsupportedOS, kControlConfiguration,
  kControlAuthentication, kHandshake, kChallengeExpired, kUserSession, kInvalidDescriptor,
  kPeerToken, kDynamicSignature,
};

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

// This type is private and deliberately has no issuer in this increment.
// Only an approved product release spec may supply a role requirement.
struct MacPeerAdmission::ReleaseSpec {
  std::string designated_requirement;
  uint32_t protocol;
};

class MacPeerAdmission::QuarantinedSocket {
 public:
  explicit QuarantinedSocket(int fd) : fd_(fd) {}
  QuarantinedSocket(const QuarantinedSocket&) = delete;
  QuarantinedSocket& operator=(const QuarantinedSocket&) = delete;
  ~QuarantinedSocket() { if (fd_ >= 0) close(fd_); }

 private:
  friend class Control;
  const int fd_;
  PeerGeneration pending_correlation_{};
  // No descriptor release, key transport, or conversion to AdmittedPeer.
};

class MacPeerAdmission::Control {
 public:
  // Builds only the receive-side policy. The supplied connection must be an
  // unused owned connection; this method never creates, activates or resumes it.
  static std::shared_ptr<Control> Arm(xpc_connection_t connection,
                                      const ReleaseSpec* spec,
                                      const std::array<uint64_t, 2>& nonce,
                                      Monotonic::time_point expires, AdmissionStage& stage);
  ~Control() { xpc_connection_cancel(connection_); }

  // A successful inspection still leaves the socket quarantined. Product AF
  // must receive and validate the challenge on that exact socket before a
  // future private admission step can build the one-shot channel.
  std::unique_ptr<QuarantinedSocket> HoldForSameSocketHello(
      std::unique_ptr<QuarantinedSocket> socket, AdmissionStage& stage);

 private:
  struct Hello {
    Identity sender;
    PeerGeneration generation;
  };
  Control(xpc_connection_t connection, ScopedCF<SecRequirementRef> requirement,
          Identity local, uint32_t protocol, std::array<uint64_t, 2> nonce,
          Monotonic::time_point expires)
      : connection_(connection), requirement_(std::move(requirement)), local_(local),
        protocol_(protocol), nonce_(nonce), expires_(expires) {}
  void Receive(xpc_object_t event);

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
  if (!spec || !spec->protocol || spec->designated_requirement.empty() ||
      spec->designated_requirement.size() > 4096 ||
      spec->designated_requirement.find('\0') != std::string::npos) return {};
  stage = AdmissionStage::kControlConfiguration;
  if (!connection || xpc_connection_get_name(connection) ||
      nonce == std::array<uint64_t, 2>{}) return {};
  if (Monotonic::now() >= expires) { stage = AdmissionStage::kChallengeExpired; return {}; }
  const auto local = SelfIdentity();
  if (!local) { stage = AdmissionStage::kUserSession; return {}; }
  const auto& text = spec->designated_requirement;
  ScopedCF<CFStringRef> string(CFStringCreateWithBytes(
      nullptr, reinterpret_cast<const UInt8*>(text.data()), text.size(), kCFStringEncodingUTF8,
      false));
  if (!string) return {};
  SecRequirementRef parsed = nullptr;
  const auto status = SecRequirementCreateWithString(string.get(), kSecCSDefaultFlags, &parsed);
  ScopedCF<SecRequirementRef> requirement(parsed);
  if (status != errSecSuccess || !requirement) return {};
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
  std::lock_guard lock(mutex_);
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
  if (xpc_dictionary_get_count(event) != 4) return;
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
  hello_.emplace(Hello{peer, PeerGeneration{protocol_, *generation, nonce_}});
  control_status_ = AdmissionStage::kAuthenticatedControlHello;
}

std::unique_ptr<MacPeerAdmission::QuarantinedSocket>
MacPeerAdmission::Control::HoldForSameSocketHello(
    std::unique_ptr<QuarantinedSocket> socket, AdmissionStage& stage) {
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
  if (!socket || socket->fd_ < 0) return {};
  const int fd = socket->fd_;
  const int flags = fcntl(fd, F_GETFD);
  struct stat before{}, after{};
  if (flags < 0 || (flags & FD_CLOEXEC) == 0 ||
      fstat(fd, &before) != 0 || !S_ISSOCK(before.st_mode)) return {};
  stage = AdmissionStage::kPeerToken;
  const auto token = PeerToken(fd);
  if (!token || audit_token_to_pidversion(*token) <= 0) return {};
  const auto& sender = hello->sender;
  stage = AdmissionStage::kUserSession;
  if (audit_token_to_euid(*token) != sender.user || audit_token_to_asid(*token) != sender.login ||
      audit_token_to_pid(*token) != sender.pid) return {};
  stage = AdmissionStage::kDynamicSignature;
  if (!MatchesRole(*token, requirement_.get())) return {};
  stage = AdmissionStage::kPeerToken;
  const auto current = PeerToken(fd);
  if (!current || std::memcmp(&*token, &*current, sizeof(*token)) != 0 ||
      fstat(fd, &after) != 0 || before.st_dev != after.st_dev ||
      before.st_ino != after.st_ino) return {};
  {
    std::lock_guard lock(mutex_);
    if (invalidated_) {
      stage = AdmissionStage::kControlAuthentication;
      return {};
    }
    if (Monotonic::now() >= expires_) {
      stage = AdmissionStage::kChallengeExpired;
      return {};
    }
    socket->pending_correlation_ = hello->generation;
  }
  // The same-FD protocol HELLO is not yet implemented. No system admission,
  // publication, editable socket or implicit fallback can result from this.
  stage = AdmissionStage::kAwaitingSameSocketHello;
  return socket;
}

}  // namespace mozc::client
