// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "mac/swift_input_candidate/MacPeerAdmission.h"

#include <Security/Security.h>
#include <bsm/libbsm.h>
#include <fcntl.h>
#include <limits.h>
#include <mach/mach.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#include <xpc/xpc.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>

#include "ipc/fixed_peer_frame.h"
#include "ipc/fixed_peer_socket_io.h"
#include "ipc/ipc.h"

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

ScopedCF<SecRequirementRef> ParseRequirement(CFStringRef text) {
  SecRequirementRef value = nullptr;
  if (!text) return {};
  const auto result = SecRequirementCreateWithString(text, kSecCSDefaultFlags, &value);
  ScopedCF<SecRequirementRef> requirement(value);
  if (result != errSecSuccess) return {};
  return requirement;
}

ScopedCF<SecRequirementRef> ParseRequirement(std::string_view text) {
  ScopedCF<CFStringRef> string(CFStringCreateWithBytes(
      nullptr, reinterpret_cast<const UInt8*>(text.data()), text.size(), kCFStringEncodingUTF8,
      false));
  return ParseRequirement(string.get());
}

constexpr std::string_view kHelperRelative = "XPCServices/TitiqSwiftCandidateIPCConverter.xpc";
constexpr SecCSFlags kReleaseValidation = kSecCSNoNetworkAccess | kSecCSConsiderExpiration |
    kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures |
    kSecCSRestrictSymlinks;

std::string ReleaseRequirement(std::string_view id, std::string_view approved_team) {
  // Developer ID Application only. The Developer ID CA and application leaf
  // markers identify the class, not our Team; the independent pin does that.
  return "anchor apple generic and identifier \"" + std::string(id) +
      "\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
      " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
      " and certificate leaf[subject.OU] = \"" + std::string(approved_team) + "\"";
}

bool ValidClosedPolicy(std::string_view id, std::string_view team) {
  return team.size() == 10 &&
      std::all_of(team.begin(), team.end(), [](char c) {
        return (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
      }) && id.size() <= 200 && id.ends_with(".SwiftCandidateIPC") &&
      std::all_of(id.begin(), id.end(), [](char c) {
        return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
            (c >= '0' && c <= '9') || c == '.' || c == '-';
      });
}

bool IsPhysicalDirectory(const std::string& path) {
  std::array<char, PATH_MAX> resolved{};
  struct stat node{};
  return !path.empty() && path.front() == '/' && realpath(path.c_str(), resolved.data()) &&
      path == resolved.data() && lstat(path.c_str(), &node) == 0 && S_ISDIR(node.st_mode);
}

// Read the explicit nested-code entry, not mere existence under XPCServices.
// The caller validates the outer's signed resource envelope with Security.
ScopedCF<CFPropertyListRef> ReadCodeResources(const std::string& contents) {
  const std::string signature = contents + "/_CodeSignature";
  if (!IsPhysicalDirectory(signature)) return {};
  const int fd = open((signature + "/CodeResources").c_str(),
                      O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
  if (fd < 0) return {};
  auto read = [fd]() -> ScopedCF<CFDataRef> {
    struct stat status{};
    if (fstat(fd, &status) != 0 || !S_ISREG(status.st_mode) ||
        status.st_size <= 0 || status.st_size > 1024 * 1024) return {};
    std::string bytes(static_cast<size_t>(status.st_size), '\0');
    size_t done = 0;
    while (done < bytes.size()) {
      const auto n = ::read(fd, bytes.data() + done, bytes.size() - done);
      if (n <= 0) return {};
      done += static_cast<size_t>(n);
    }
    char extra = 0;
    if (::read(fd, &extra, 1) != 0) return {};
    return ScopedCF<CFDataRef>(CFDataCreate(
        nullptr, reinterpret_cast<const UInt8*>(bytes.data()), bytes.size()));
  };
  const auto bytes = read();
  if (close(fd) != 0 || !bytes) return {};
  return ScopedCF<CFPropertyListRef>(
      CFPropertyListCreateWithData(nullptr, bytes.get(), kCFPropertyListImmutable, nullptr, nullptr));
}

CFTypeRef Field(CFTypeRef value, CFStringRef key) {
  if (!value || CFGetTypeID(value) != CFDictionaryGetTypeID()) return nullptr;
  return CFDictionaryGetValue(static_cast<CFDictionaryRef>(value), key);
}

bool HasExpectedHelperSeal(const std::string& contents, SecStaticCodeRef helper) {
  const auto envelope = ReadCodeResources(contents);
  ScopedCF<CFStringRef> key(CFStringCreateWithBytes(
      nullptr, reinterpret_cast<const UInt8*>(kHelperRelative.data()), kHelperRelative.size(),
      kCFStringEncodingUTF8, false));
  if (!envelope || !key) return false;
  const auto entry = Field(Field(envelope.get(), CFSTR("files2")), key.get());
  if (Field(entry, CFSTR("optional")) || Field(entry, CFSTR("symlink"))) return false;
  const auto requirement = Field(entry, CFSTR("requirement"));
  const auto cdhash = Field(entry, CFSTR("cdhash"));
  if (!requirement || CFGetTypeID(requirement) != CFStringGetTypeID() ||
      !cdhash || CFGetTypeID(cdhash) != CFDataGetTypeID() ||
      CFDataGetLength(static_cast<CFDataRef>(cdhash)) != 20) return false;
  const auto text = static_cast<CFStringRef>(requirement);
  if (CFStringGetLength(text) == 0 || CFStringGetLength(text) > 4096) return false;
  const auto seal = ParseRequirement(text);
  if (!seal || SecStaticCodeCheckValidity(helper, kReleaseValidation, seal.get()) != errSecSuccess) {
    return false;
  }
  CFDictionaryRef info = nullptr;
  const auto result = SecCodeCopySigningInformation(helper, kSecCSDefaultFlags, &info);
  const ScopedCF<CFDictionaryRef> signing(info);
  const auto hashes = Field(signing.get(), kSecCodeInfoCdHashes);
  if (result != errSecSuccess || !hashes || CFGetTypeID(hashes) != CFArrayGetTypeID()) return false;
  const auto array = static_cast<CFArrayRef>(hashes);
  for (CFIndex i = 0; i < CFArrayGetCount(array); ++i) {
    const auto actual = CFArrayGetValueAtIndex(array, i);
    if (actual && CFGetTypeID(actual) == CFDataGetTypeID() && CFEqual(actual, cdhash)) return true;
  }
  return false;
}

}  // namespace

struct MacPeerAdmission::ReleaseSpec {
  const std::string peer_requirement;
  const uint32_t protocol = IPC_PROTOCOL_VERSION;

  static std::optional<ReleaseSpec> FromCurrentBundle(std::string_view outer_id,
                                                      std::string_view pinned_team) {
    if (!ValidClosedPolicy(outer_id, pinned_team)) return {};
    const auto app_requirement = ParseRequirement(ReleaseRequirement(outer_id, pinned_team));
    std::string text = ReleaseRequirement(std::string(outer_id) + ".Converter", pinned_team);
    const auto helper_requirement = ParseRequirement(text);
    if (!app_requirement || !helper_requirement) return {};

    SecCodeRef running = nullptr;
    const auto copied_self = SecCodeCopySelf(kSecCSDefaultFlags, &running);
    const ScopedCF<SecCodeRef> self(running);
    if (copied_self != errSecSuccess || !self) return {};
    if (SecCodeCheckValidity(self.get(), kSecCSNoNetworkAccess | kSecCSConsiderExpiration,
                             app_requirement.get()) != errSecSuccess) return {};

    SecStaticCodeRef app = nullptr;
    const auto copied_static = SecCodeCopyStaticCode(self.get(), kSecCSUseAllArchitectures, &app);
    const ScopedCF<SecStaticCodeRef> outer(app);
    if (copied_static != errSecSuccess || !outer) return {};
    CFURLRef url = nullptr;
    const auto copied_path = SecCodeCopyPath(outer.get(), kSecCSDefaultFlags, &url);
    const ScopedCF<CFURLRef> app_url(url);
    if (copied_path != errSecSuccess || !app_url) return {};
    std::array<UInt8, PATH_MAX> path{};
    if (!CFURLGetFileSystemRepresentation(app_url.get(), true, path.data(), path.size())) return {};
    const std::string app_path(reinterpret_cast<const char*>(path.data()));
    if (!app_path.ends_with("/TitiqSwiftCandidateIPC.app") || !IsPhysicalDirectory(app_path)) return {};
    if (SecStaticCodeCheckValidity(outer.get(), kReleaseValidation,
                                   app_requirement.get()) != errSecSuccess) return {};

    const std::string contents = app_path + "/Contents";
    const std::string helper_path = contents + "/" + std::string(kHelperRelative);
    if (!IsPhysicalDirectory(helper_path)) return {};
    const ScopedCF<CFURLRef> helper_url(CFURLCreateFromFileSystemRepresentation(
        nullptr, reinterpret_cast<const UInt8*>(helper_path.data()), helper_path.size(), true));
    if (!helper_url) return {};
    SecStaticCodeRef nested = nullptr;
    const auto copied_nested = SecStaticCodeCreateWithPath(helper_url.get(), kSecCSDefaultFlags,
                                                           &nested);
    const ScopedCF<SecStaticCodeRef> helper(nested);
    if (copied_nested != errSecSuccess || !helper) return {};
    const auto helper_valid = SecStaticCodeCheckValidity(helper.get(), kReleaseValidation,
                                                        helper_requirement.get());
    if (helper_valid != errSecSuccess || !HasExpectedHelperSeal(contents, helper.get())) return {};
    // Static file evidence is valid only for an unmodified bundle. The
    // read-only entry discards it; it is not evidence about a running peer.
    return ReleaseSpec(std::move(text));
  }

 private:
  explicit ReleaseSpec(std::string requirement) : peer_requirement(std::move(requirement)) {}
};

__attribute__((visibility("hidden")))
bool InspectClosedCandidateRelease(std::string_view outer_id, std::string_view pinned_team) {
  return MacPeerAdmission::ReleaseSpec::FromCurrentBundle(outer_id, pinned_team).has_value();
}

class MacPeerAdmission::QuarantinedSocket {
 public:
  explicit QuarantinedSocket(int fd) : fd_(fd) {}
  QuarantinedSocket(const QuarantinedSocket&) = delete;
  QuarantinedSocket& operator=(const QuarantinedSocket&) = delete;
  ~QuarantinedSocket() { if (fd_ >= 0) close(fd_); }

 private:
  friend class Control;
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

  // One non-editing exchange on the owned and authenticated descriptor.
  // Incoming protocol bytes never stand in for live control/OS evidence.
  std::unique_ptr<CorrelatedSocket> CorrelateSameSocketHello(
      std::unique_ptr<QuarantinedSocket> socket, AdmissionStage& stage);
  // Consumes the receipt on both outcomes. No access to the retained fd is
  // exposed, and an empty snapshot does not authenticate a future reply.
  std::unique_ptr<BoundarySnapshot> TakeBoundarySnapshot(
      std::unique_ptr<CorrelatedSocket> receipt, AdmissionStage& stage);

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
  if (!spec || !spec->protocol || spec->peer_requirement.empty() ||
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
  auto requirement = ParseRequirement(text);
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

std::unique_ptr<MacPeerAdmission::CorrelatedSocket>
MacPeerAdmission::Control::CorrelateSameSocketHello(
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
  auto owner = weak_from_this().lock();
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
  // Transfer only completes the current frame's suffix. The control
  // transaction was consumed above, so a failed read cannot replay HELLO.
  if (!wire::Transfer(fd, request, true, expires_) ||
      !wire::Transfer(fd, ack, false, expires_)) {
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
