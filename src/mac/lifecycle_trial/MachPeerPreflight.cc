// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
//
// Manual preflight only. No Mozc Session, AppKit, installed service, or edits.

#include <bsm/libbsm.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <mach/mach_param.h>
#include <signal.h>
#include <spawn.h>
#include <sys/spawn.h>
#include <sys/wait.h>
#include <unistd.h>

#include <array>
#include <cerrno>
#include <charconv>
#include <chrono>
#include <cstddef>
#include <cstdio>
#include <cstring>
#include <optional>
#include <string_view>
#include <thread>
#include <utility>

namespace {
using namespace std::chrono_literals;
constexpr int kHold = 77;
constexpr int kNoInvitation = 76;
constexpr mach_msg_timeout_t kMessageMs = 2500;
constexpr mach_msg_id_t kHello = 1;
constexpr mach_msg_id_t kAck = 2;

mach_port_t Task() { return mach_task_self(); }

class ReceiveRight {
 public:
  ReceiveRight() = default;
  ReceiveRight(const ReceiveRight&) = delete;
  ~ReceiveRight() { Close(); }
  bool Close() {
    if (!MACH_PORT_VALID(name)) return true;
    if (mach_port_destroy(Task(), name) != KERN_SUCCESS) return false;
    name = MACH_PORT_NULL;
    return true;
  }
  bool Allocate() {
    return mach_port_allocate(Task(), MACH_PORT_RIGHT_RECEIVE, &name) == KERN_SUCCESS;
  }
  bool AddSendRight() const {
    return mach_port_insert_right(Task(), name, name, MACH_MSG_TYPE_MAKE_SEND) == KERN_SUCCESS;
  }
  mach_port_t name = MACH_PORT_NULL;
};

class SendRight {
 public:
  SendRight() = default;
  SendRight(const SendRight&) = delete;
  ~SendRight() { Close(); }
  bool Close() {
    if (!MACH_PORT_VALID(name)) return true;
    if (mach_port_deallocate(Task(), name) != KERN_SUCCESS) return false;
    name = MACH_PORT_NULL;
    return true;
  }
  mach_port_t name = MACH_PORT_NULL;
};

bool HasType(mach_port_t port, mach_port_type_t expected) {
  mach_port_type_t type = 0;
  return MACH_PORT_VALID(port) && mach_port_type(Task(), port, &type) == KERN_SUCCESS &&
         (type & expected) != 0;
}

using Slots = std::array<mach_port_t, TASK_PORT_REGISTER_MAX>;
class RegisteredPorts {
 public:
  RegisteredPorts() = default;
  RegisteredPorts(const RegisteredPorts&) = delete;
  ~RegisteredPorts() { Close(); }
  bool Close() {
    if (!ports_) return true;
    bool clean = true;
    for (mach_msg_type_number_t i = 0; i < length_; ++i) {
      if (MACH_PORT_VALID(ports_[i]) && mach_port_deallocate(Task(), ports_[i]) != KERN_SUCCESS)
        clean = false;
    }
    auto* old = std::exchange(ports_, nullptr);
    const auto bytes = std::exchange(length_, 0) * sizeof(mach_port_t);
    return vm_deallocate(Task(), reinterpret_cast<vm_address_t>(old), bytes) == KERN_SUCCESS && clean;
  }
  bool Read() {
    result_ = mach_ports_lookup(Task(), &ports_, &length_);
    return result_ == KERN_SUCCESS && length_ <= TASK_PORT_REGISTER_MAX &&
           (ports_ != nullptr || length_ == 0);
  }
  kern_return_t result() const { return result_; }
  mach_msg_type_number_t count() const { return length_; }
  Slots Copy() const {
    Slots result{};
    for (mach_msg_type_number_t i = 0; i < length_; ++i) result[i] = ports_[i];
    return result;
  }

 private:
  mach_port_array_t ports_ = nullptr;
  mach_msg_type_number_t length_ = 0;
  kern_return_t result_ = KERN_FAILURE;
};

class Introduction {
 public:
  Introduction() = default;
  Introduction(const Introduction&) = delete;
  ~Introduction() {
    if (changed_) Restore();
  }
  std::optional<int> Install() {
    if (!original_.Read() || !receive_.Allocate() || !receive_.AddSendRight()) return {};
    Slots copy = original_.Copy();
    // A spawned task may inherit the whole stash. Do not give it any
    // unrelated registered rights even if there is another free slot.
    if (copy != Slots{}) return {};
    copy.front() = receive_.name;
    changed_ = mach_ports_register(Task(), copy.data(), copy.size()) == KERN_SUCCESS;
    if (!changed_) return {};
    return 0;
  }
  bool Restore() {
    if (!changed_) return false;
    Slots previous = original_.Copy();
    if (mach_ports_register(Task(), previous.data(), previous.size()) != KERN_SUCCESS) return false;
    changed_ = false;
    RegisteredPorts actual;
    const bool restored = actual.Read() && actual.Copy() == previous;
    const bool actual_closed = actual.Close();
    return original_.Close() && restored && actual_closed;
  }
  bool Close() { return receive_.Close(); }
  mach_port_t name() const { return receive_.name; }

 private:
  RegisteredPorts original_;
  ReceiveRight receive_;
  bool changed_ = false;
};

struct Identity {
  pid_t pid;
  uid_t euid;
  au_asid_t asid;
  int version;
};

Identity Identify(audit_token_t audit) {
  return {audit_token_to_pid(audit), audit_token_to_euid(audit),
          audit_token_to_asid(audit), audit_token_to_pidversion(audit)};
}

struct SelfAudit {
  kern_return_t result;
  mach_msg_type_number_t count;
  std::optional<Identity> identity;
  bool PidMatches() const { return identity && identity->pid == getpid(); }
  bool EuidMatches() const { return identity && identity->euid == geteuid(); }
  bool HasAuditSession() const { return identity && identity->asid != 0; }
  bool HasPidVersion() const { return identity && identity->version > 0; }
  bool Acceptable() const {
    return PidMatches() && EuidMatches() && HasAuditSession() && HasPidVersion();
  }
};

SelfAudit ReadSelfAudit() {
  audit_token_t token{};
  mach_msg_type_number_t count = TASK_AUDIT_TOKEN_COUNT;
  const auto result = task_info(Task(), TASK_AUDIT_TOKEN,
                               reinterpret_cast<task_info_t>(&token), &count);
  const bool complete = result == KERN_SUCCESS && count == TASK_AUDIT_TOKEN_COUNT;
  return {result, count, complete ? std::optional(Identify(token)) : std::nullopt};
}

std::optional<Identity> Self() {
  const SelfAudit facts = ReadSelfAudit();
  return facts.Acceptable() ? facts.identity : std::nullopt;
}

bool Matches(const Identity& sender, pid_t pid, const Identity& self) {
  return pid > 1 && sender.pid == pid && sender.euid == self.euid &&
         sender.asid == self.asid && sender.version > 0;
}

struct Hello {
  mach_msg_header_t header;
  mach_msg_body_t body;
  mach_msg_port_descriptor_t endpoint;
};

template <class Wire>
struct Received {
  Wire wire{};
  mach_msg_max_trailer_t trailer{};
  bool received = false;
  mach_msg_return_t receipt = KERN_FAILURE;
  ~Received() { Dispose(); }
  void Dispose() {
    if (std::exchange(owns_message_, false))
      mach_msg_destroy(reinterpret_cast<mach_msg_header_t*>(&wire));
  }
  std::optional<Identity> Read(mach_port_t from, mach_msg_id_t id, bool complex) {
    static_assert(offsetof(Received, trailer) == sizeof(Wire));
    auto* header = reinterpret_cast<mach_msg_header_t*>(&wire);
    const auto options = MACH_RCV_MSG | MACH_RCV_TIMEOUT |
        MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) |
        MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT);
    receipt = mach_msg(header, options, 0, sizeof(Wire) + sizeof(trailer), from,
                       kMessageMs, MACH_PORT_NULL);
    received = receipt == MACH_MSG_SUCCESS;
    owns_message_ = received;
    if (!received || header->msgh_id != id || header->msgh_size != sizeof(Wire) ||
        header->msgh_local_port != from || header->msgh_remote_port != MACH_PORT_NULL ||
        header->msgh_voucher_port != MACH_PORT_NULL ||
        ((header->msgh_bits & MACH_MSGH_BITS_COMPLEX) != 0) != complex) return {};
    mach_msg_audit_trailer_t audit;
    std::memcpy(&audit, &trailer, sizeof(audit));
    if (audit.msgh_trailer_type != MACH_MSG_TRAILER_FORMAT_0 ||
        audit.msgh_trailer_size != sizeof(audit)) return {};
    return Identify(audit.msgh_audit);
  }

  // Keep all members under the same access to make the Mach buffer offset
  // check use a standard-layout object on both supported SDK architectures.
  bool owns_message_ = false;
};

bool Send(mach_msg_header_t& message) {
  return mach_msg(&message, MACH_SEND_MSG | MACH_SEND_TIMEOUT, message.msgh_size, 0,
                  MACH_PORT_NULL, kMessageMs, MACH_PORT_NULL) == MACH_MSG_SUCCESS;
}

template <class Integer>
bool Parse(std::string_view source, Integer& value) {
  const auto result = std::from_chars(source.data(), source.data() + source.size(), value);
  return result.ec == std::errc() && result.ptr == source.data() + source.size();
}

class Child {
 public:
  Child() = default;
  Child(const Child&) = delete;
  ~Child() {
    if (pid_ > 1) StopAndReap();
  }
  bool Start(int slot, const Identity& self) {
    struct sigaction mode {};
    if (sigaction(SIGCHLD, nullptr, &mode) != 0 || mode.sa_handler != SIG_DFL ||
        (mode.sa_flags & SA_NOCLDWAIT) != 0) return false;
    std::array<char, 4096> executable{};
    uint32_t size = executable.size();
    if (_NSGetExecutablePath(executable.data(), &size) != 0 || executable[0] != '/') return false;
    char slot_arg[16], pid_arg[32], version_arg[32];
    std::snprintf(slot_arg, sizeof(slot_arg), "%d", slot);
    std::snprintf(pid_arg, sizeof(pid_arg), "%d", self.pid);
    std::snprintf(version_arg, sizeof(version_arg), "%d", self.version);
    char child_arg[] = "--child";
    char* args[] = {executable.data(), child_arg, slot_arg, pid_arg, version_arg, nullptr};
    char* env[] = {nullptr};  // Not the host's environment or a profile.
    posix_spawnattr_t attrs;
    if (posix_spawnattr_init(&attrs) != 0) return false;
    pid_t created = 0;
    const int flags = posix_spawnattr_setflags(&attrs, POSIX_SPAWN_CLOEXEC_DEFAULT);
    const int spawned = flags == 0 ?
        posix_spawn(&created, executable.data(), nullptr, &attrs, args, env) : flags;
    posix_spawnattr_destroy(&attrs);
    if (spawned != 0 || created <= 1) return false;
    pid_ = created;
    return true;
  }
  pid_t pid() const { return pid_; }
  bool Reap() {
    if (pid_ <= 1) return false;
    const auto deadline = std::chrono::steady_clock::now() + 2s;
    do {
      const pid_t result = waitpid(pid_, &status, WNOHANG);
      if (result == pid_) {
        pid_ = 0;
        return true;
      }
      if (result < 0 && errno != EINTR) {
        if (errno == ECHILD) pid_ = 0;  // Never signal a PID no longer owned.
        return false;
      }
      std::this_thread::sleep_for(10ms);
    } while (std::chrono::steady_clock::now() < deadline);
    return false;
  }
  bool StopAndReap() {
    if (pid_ <= 1) return false;
    // At this point an unreaped PID of this single-threaded test is still
    // our child. No process search, name lookup or signal to another PID.
    kill(pid_, SIGKILL);
    return Reap();
  }
  int status = -1;

 private:
  pid_t pid_ = 0;
};

int RunChild(std::string_view slot_arg, std::string_view pid_arg, std::string_view version_arg) {
  int slot = -1, version = 0;
  pid_t parent = 0;
  if (!Parse(slot_arg, slot) || slot < 0 || slot >= TASK_PORT_REGISTER_MAX ||
      !Parse(pid_arg, parent) || parent <= 1 || parent != getppid() ||
      !Parse(version_arg, version) || version <= 0) return 1;
  const auto self = Self();
  if (!self) return 1;
  RegisteredPorts inherited;
  if (!inherited.Read()) return kNoInvitation;
  const auto intro = inherited.Copy()[slot];
  if (!HasType(intro, MACH_PORT_TYPE_SEND)) return kNoInvitation;
  ReceiveRight endpoint;
  if (!endpoint.Allocate()) return 1;
  Hello hello{};
  hello.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0) | MACH_MSGH_BITS_COMPLEX;
  hello.header.msgh_size = sizeof(hello);
  hello.header.msgh_remote_port = intro;
  hello.header.msgh_id = kHello;
  hello.body.msgh_descriptor_count = 1;
  hello.endpoint.name = endpoint.name;
  hello.endpoint.disposition = MACH_MSG_TYPE_MAKE_SEND;
  hello.endpoint.type = MACH_MSG_PORT_DESCRIPTOR;
  if (!Send(hello.header)) return 1;
  Received<mach_msg_header_t> ack;
  const auto sender = ack.Read(endpoint.name, kAck, false);
  if (!sender || !Matches(*sender, parent, *self) || sender->version != version) return 1;
  ack.Dispose();
  const bool endpoint_closed = endpoint.Close();
  return inherited.Close() && endpoint_closed ? 0 : 1;
}

// This switch does not enter Introduction or Child. Both queries are on
// this task; Close only gives back the extra references returned by lookup.
int DiagnoseSelfOnly() {
  const SelfAudit audit = ReadSelfAudit();
  RegisteredPorts slots;
  const bool valid_slots = slots.Read();
  const auto slots_result = slots.result();
  const auto slots_count = slots.count();
  const bool all_empty = valid_slots && slots.Copy() == Slots{};
  const bool copies_closed = slots.Close();
  std::printf("{\"stage\":\"diagnose_self_only\",\"status\":\"%s\","
              "\"task_info_result\":%d,\"task_info_count\":%u,\"expected_count\":%u,"
              "\"audit_token_available\":%d,\"pid_matches\":%d,\"euid_matches\":%d,"
              "\"audit_session_present\":%d,\"pid_version_present\":%d,\"self_audit_acceptable\":%d,"
              "\"lookup_result\":%d,\"lookup_count\":%u,\"valid_slot_snapshot\":%d,"
              "\"all_registered_slots_empty\":%d,\"snapshot_references_closed\":%d,"
              "\"created_rights\":0,\"registrations\":0,\"spawns\":0,\"messages\":0,\"edits\":0}\n",
              copies_closed ? "OBSERVED" : "FAILED_CLEANUP", audit.result, audit.count,
              static_cast<unsigned>(TASK_AUDIT_TOKEN_COUNT), audit.identity.has_value(),
              audit.PidMatches(), audit.EuidMatches(), audit.HasAuditSession(), audit.HasPidVersion(),
              audit.Acceptable(), slots_result, slots_count, valid_slots, all_empty, copies_closed);
  return copies_closed ? 0 : 1;
}

int RunParent() {
  const auto self = Self();
  Introduction intro;
  const auto slot = self ? intro.Install() : std::nullopt;
  if (!slot) {
    std::puts("{\"stage\":\"preflight\",\"status\":\"HOLD\",\"reason\":\"no_private_slot_or_self_audit\",\"edits\":0}");
    return kHold;
  }
  Child child;
  const bool spawned = child.Start(*slot, *self);
  const bool restored = intro.Restore();
  Received<Hello> hello;
  SendRight endpoint;
  const auto audit = spawned && restored ? hello.Read(intro.name(), kHello, true) : std::nullopt;
  const bool matches = audit && Matches(*audit, child.pid(), *self);
  const bool received_right = matches && hello.wire.body.msgh_descriptor_count == 1 &&
      hello.wire.endpoint.type == MACH_MSG_PORT_DESCRIPTOR &&
      hello.wire.endpoint.disposition == MACH_MSG_TYPE_PORT_SEND &&
      hello.wire.endpoint.name != intro.name() &&
      HasType(hello.wire.endpoint.name, MACH_PORT_TYPE_SEND);
  bool acked = false;
  if (received_right) {
    endpoint.name = std::exchange(hello.wire.endpoint.name, MACH_PORT_NULL);
    mach_msg_header_t ack{};
    ack.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
    ack.msgh_size = sizeof(ack);
    ack.msgh_remote_port = endpoint.name;
    ack.msgh_id = kAck;
    acked = Send(ack);
  }
  hello.Dispose();
  const bool natural = spawned && child.Reap();
  const bool reaped = natural || (spawned && child.StopAndReap());
  const auto child_exit = reaped && WIFEXITED(child.status) ? WEXITSTATUS(child.status) : -1;
  const bool terminal = acked && reaped && HasType(endpoint.name, MACH_PORT_TYPE_DEAD_NAME);
  const bool endpoint_closed = endpoint.Close();
  const bool introduce_closed = intro.Close();
  const bool clean = restored && endpoint_closed && introduce_closed;
  const bool passed = clean && received_right && acked && natural && child_exit == 0 && terminal;
  const bool hold = clean && reaped && !audit && !received_right;
  const char* reason = "verified";
  if (!passed) {
    if (!clean) reason = "cleanup";
    else if (!spawned) reason = "spawn";
    else if (!hello.received) reason = child_exit == kNoInvitation ? "child_has_no_invitation" : "hello_absent";
    else if (!audit) reason = "hello_or_audit_missing";
    else if (!matches) reason = "child_audit_mismatch";
    else if (!received_right) reason = "individual_right_invalid";
    else reason = "child_ack_or_exit";
  }
  std::printf("{\"stage\":\"preflight\",\"status\":\"%s\",\"reason\":\"%s\",\"spawned\":%d,"
              "\"registered_slots_restored\":%d,\"hello_received\":%d,\"hello_mach_return\":%d,"
              "\"hello_audit_available\":%d,\"child_audit_matched\":%d,\"individual_right\":%d,"
              "\"ack_sent\":%d,\"child_reaped\":%d,\"child_exit\":%d,\"endpoint_dead\":%d,"
              "\"parent_rights_closed\":%d,\"edits\":0}\n",
              passed ? "PASS" : (hold ? "HOLD" : "FAIL"), reason, spawned, restored, hello.received,
              hello.receipt, audit.has_value(), matches, received_right, acked, reaped,
              child_exit, terminal, clean);
  return passed ? 0 : (hold ? kHold : 1);
}
}  // namespace

int main(int argc, char* argv[]) {
  if (argc == 2 && std::string_view(argv[1]) == "--diagnose-self-only") return DiagnoseSelfOnly();
  if (argc == 2 && std::string_view(argv[1]) == "--preflight") return RunParent();
  if (argc == 5 && std::string_view(argv[1]) == "--child") return RunChild(argv[2], argv[3], argv[4]);
  return 64;
}
