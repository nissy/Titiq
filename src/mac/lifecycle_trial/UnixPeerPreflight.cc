// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
//
// Manual fixture only. The only data on a private AF_UNIX connection is HELLO/ACK.

#ifndef TITIQ_VERIFY_INSTANCE
#error This process is only available to the isolated manual verification build.
#endif

#include <bsm/libbsm.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <charconv>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <optional>
#include <string>
#include <string_view>
#include <thread>
#include <utility>

namespace {
using namespace std::chrono_literals;
using Clock = std::chrono::steady_clock;
using Deadline = Clock::time_point;
constexpr int kHold = 77;
constexpr char kBase[] = "/private/tmp";
constexpr char kSocket[] = "peer";

class Fd {
 public:
  explicit Fd(int fd = -1) : fd_(fd) {}
  Fd(const Fd&) = delete;
  Fd& operator=(const Fd&) = delete;
  ~Fd() { Close(); }
  int get() const { return fd_; }
  bool valid() const { return fd_ >= 0; }
  bool Close() {
    // On a close error, do not repeat on an integer that may have been reused.
    return fd_ < 0 || close(std::exchange(fd_, -1)) == 0;
  }

 private:
  int fd_;
};

struct UnixAddress {
  sockaddr_un address{};
  bool Set(const std::string& path) {
    if (path.size() >= sizeof(address.sun_path) || path.empty() || path.front() != '/') return false;
    std::memcpy(address.sun_path, path.c_str(), path.size() + 1);
    address.sun_family = AF_UNIX;
    address.sun_len = SUN_LEN(&address);
    return true;
  }
  const sockaddr* Get() const { return reinterpret_cast<const sockaddr*>(&address); }
  socklen_t Size() const { return address.sun_len; }
};

bool SameNode(const struct stat& a, const struct stat& b) {
  return a.st_dev == b.st_dev && a.st_ino == b.st_ino;
}

bool TrustedDirectory(const struct stat& info) {
  return S_ISDIR(info.st_mode) && info.st_uid == geteuid() && (info.st_mode & 07777) == 0700;
}

bool CheckChildPath(std::string_view path) {
  const std::string prefix = std::string(kBase) + "/tq-peer.";
  const std::string suffix = std::string("/") + kSocket;
  if (!path.starts_with(prefix) || !path.ends_with(suffix) ||
      path.size() != prefix.size() + 6 + suffix.size()) return false;
  const auto identifier = path.substr(prefix.size(), 6);
  for (const char c : identifier) {
    if (!((c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')))
      return false;
  }
  const std::string directory(path.substr(0, path.size() - suffix.size()));
  struct stat indexed{}, opened{}, bound{};
  if (lstat(directory.c_str(), &indexed) != 0 || !TrustedDirectory(indexed)) return false;
  Fd dir(open(directory.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
  const bool same = dir.valid() && fstat(dir.get(), &opened) == 0 &&
      TrustedDirectory(opened) && SameNode(indexed, opened) &&
      fstatat(dir.get(), kSocket, &bound, AT_SYMLINK_NOFOLLOW) == 0 &&
      S_ISSOCK(bound.st_mode) && bound.st_uid == geteuid();
  return dir.Close() && same;
}

class PrivateName {
 public:
  PrivateName() = default;
  PrivateName(const PrivateName&) = delete;
  ~PrivateName() { Close(); }
  bool Create() {
    struct stat base{};
    if (geteuid() == 0 || geteuid() != getuid() || lstat(kBase, &base) != 0 ||
        !S_ISDIR(base.st_mode) || base.st_uid != 0 || !(base.st_mode & S_ISVTX)) return false;
    std::string pattern = std::string(kBase) + "/tq-peer.XXXXXX";
    if (!mkdtemp(pattern.data())) return false;
    path_ = std::move(pattern);
    if (lstat(path_.c_str(), &dir_node_) != 0 || !TrustedDirectory(dir_node_)) return false;
    dir_id_known_ = true;
    dir_fd_ = open(path_.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    struct stat opened{};
    return dir_fd_ >= 0 && fstat(dir_fd_, &opened) == 0 && TrustedDirectory(opened) &&
           SameNode(dir_node_, opened);
  }
  bool Bind(int fd) {
    UnixAddress address;
    if (dir_fd_ < 0 || !address.Set(SocketPath())) return false;
    struct stat existing{}, named_dir{};
    if (fstatat(dir_fd_, kSocket, &existing, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT ||
        lstat(path_.c_str(), &named_dir) != 0 || !TrustedDirectory(named_dir) ||
        !SameNode(dir_node_, named_dir)) return false;
    if (bind(fd, address.Get(), address.Size()) != 0) return false;
    const bool known = fstatat(dir_fd_, kSocket, &socket_node_, AT_SYMLINK_NOFOLLOW) == 0 &&
        S_ISSOCK(socket_node_.st_mode) && socket_node_.st_uid == geteuid();
    socket_id_known_ = known;
    return known;
  }
  std::string SocketPath() const { return path_ + "/" + kSocket; }
  bool RemoveBoundName() {
    if (!socket_id_known_) return false;
    struct stat now{};
    if (dir_fd_ < 0 || fstatat(dir_fd_, kSocket, &now, AT_SYMLINK_NOFOLLOW) != 0 ||
        !S_ISSOCK(now.st_mode) || !SameNode(socket_node_, now) ||
        unlinkat(dir_fd_, kSocket, 0) != 0) return false;
    socket_id_known_ = false;
    return true;
  }
  bool Close() {
    const bool socket_closed = !socket_id_known_ || RemoveBoundName();
    const bool fd_closed = dir_fd_ < 0 || close(std::exchange(dir_fd_, -1)) == 0;
    if (path_.empty()) return socket_closed && fd_closed;
    struct stat now{};
    if (!dir_id_known_ || lstat(path_.c_str(), &now) != 0 || !TrustedDirectory(now) ||
        !SameNode(dir_node_, now) || rmdir(path_.c_str()) != 0) return false;
    path_.clear();
    return socket_closed && fd_closed;
  }

 private:
  std::string path_;
  int dir_fd_ = -1;
  struct stat dir_node_{}, socket_node_{};
  bool dir_id_known_ = false;
  bool socket_id_known_ = false;
};

bool ConfigureSocket(int fd) {
  const int flags = fcntl(fd, F_GETFL);
  const int one = 1;
  return flags >= 0 && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 &&
         fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 &&
         setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) == 0;
}

bool Ready(int fd, short event, Deadline deadline) {
  while (Clock::now() < deadline) {
    const int ms = std::max(1, static_cast<int>(
        std::chrono::duration_cast<std::chrono::milliseconds>(deadline - Clock::now()).count()));
    pollfd poll_fd{fd, event, 0};
    const int result = poll(&poll_fd, 1, ms);
    if (result == 1) return (poll_fd.revents & (event | POLLHUP)) != 0;
    if (result >= 0 || errno != EINTR) return false;
  }
  return false;
}

template <class T>
bool Option(int fd, int level, int option, T& result) {
  socklen_t size = sizeof(result);
  return getsockopt(fd, level, option, &result, &size) == 0 && size == sizeof(result);
}

struct Identity {
  pid_t pid;
  uid_t user;
  gid_t group;
  au_asid_t audit_session;
  int pid_version;
};

Identity Decode(audit_token_t audit) {
  return {audit_token_to_pid(audit), audit_token_to_euid(audit), audit_token_to_egid(audit),
          audit_token_to_asid(audit), audit_token_to_pidversion(audit)};
}

std::optional<Identity> Self() {
  audit_token_t token{};
  mach_msg_type_number_t count = TASK_AUDIT_TOKEN_COUNT;
  if (task_info(mach_task_self(), TASK_AUDIT_TOKEN, reinterpret_cast<task_info_t>(&token), &count) !=
      KERN_SUCCESS || count != TASK_AUDIT_TOKEN_COUNT) return {};
  const auto me = Decode(token);
  if (me.pid != getpid() || me.user != geteuid() || me.group != getegid() ||
      me.audit_session <= 0 || me.pid_version <= 0) return {};
  return me;
}

struct ConnectedProof {
  bool pid_available = false, token_available = false, cred_available = false, matches = false;
  int pid_version = 0;
  uint8_t ObservationBits() const {
    return (pid_available ? 1 : 0) | (token_available ? 2 : 0) |
           (cred_available ? 4 : 0) | (matches ? 8 : 0);
  }
};

ConnectedProof CheckConnected(int fd, const Identity& local, pid_t expected_pid,
                              std::optional<int> expected_version = std::nullopt) {
  ConnectedProof proof;
  pid_t pid = 0;
  audit_token_t token{};
  uid_t user = 0;
  gid_t group = 0;
  proof.pid_available = Option(fd, SOL_LOCAL, LOCAL_PEERPID, pid);
  proof.token_available = Option(fd, SOL_LOCAL, LOCAL_PEERTOKEN, token);
  proof.cred_available = getpeereid(fd, &user, &group) == 0;
  if (!proof.pid_available || !proof.token_available || !proof.cred_available) return proof;
  const auto peer = Decode(token);
  proof.pid_version = peer.pid_version;
  proof.matches = expected_pid > 1 && pid == expected_pid && peer.pid == pid &&
      user == local.user && user == peer.user && group == local.group && group == peer.group &&
      peer.audit_session == local.audit_session && peer.pid_version > 0 &&
      (!expected_version || peer.pid_version == *expected_version);
  return proof;
}

// This is wire layout, not an ABI struct: tag, protocol, kind, proof observation (ACK only), reserved,
// generation(8), sequence(8, big endian), challenge(16).
using Frame = std::array<uint8_t, 40>;
constexpr uint8_t kHello = 1, kAck = 2, kChildProofObserved = 15;

Frame Hello() {
  Frame frame{'T', 'Q', 'P', 'F', 1, kHello, 0, 0};
  arc4random_buf(frame.data() + 8, 8);
  frame[23] = 1;
  arc4random_buf(frame.data() + 24, 16);
  return frame;
}

bool ValidHello(const Frame& frame) {
  constexpr std::array<uint8_t, 8> start{'T', 'Q', 'P', 'F', 1, kHello, 0, 0};
  const auto present = [](uint8_t b) { return b != 0; };
  return std::equal(start.begin(), start.end(), frame.begin()) &&
         std::any_of(frame.begin() + 8, frame.begin() + 16, present) &&
         std::none_of(frame.begin() + 16, frame.begin() + 23, present) && frame[23] == 1 &&
         std::any_of(frame.begin() + 24, frame.end(), present);
}

bool Transfer(int fd, Frame& frame, bool write, Deadline deadline) {
  size_t done = 0;
  while (done < frame.size() && Ready(fd, write ? POLLOUT : POLLIN, deadline)) {
    const ssize_t count = write ? send(fd, frame.data() + done, frame.size() - done, 0) :
                                  recv(fd, frame.data() + done, frame.size() - done, 0);
    if (count <= 0) {
      if (count < 0 && (errno == EAGAIN || errno == EINTR)) continue;
      return false;
    }
    done += static_cast<size_t>(count);  // Progress within the one non-edit frame.
  }
  return done == frame.size();
}

bool EndOfStream(int fd, Deadline deadline) {
  if (!Ready(fd, POLLIN, deadline)) return false;
  char unexpected;
  return recv(fd, &unexpected, 1, 0) == 0;
}

bool Connect(int fd, const UnixAddress& address, Deadline deadline) {
  if (connect(fd, address.Get(), address.Size()) == 0) return true;
  if (errno != EINPROGRESS || !Ready(fd, POLLOUT, deadline)) return false;
  int error = 0;
  return Option(fd, SOL_SOCKET, SO_ERROR, error) && !error;
}

class OwnChild {
 public:
  OwnChild() = default;
  OwnChild(const OwnChild&) = delete;
  ~OwnChild() {
    if (pid_ > 1) Stop(Clock::now() + 500ms);
  }
  bool Spawn(const std::string& path, const Identity& me) {
    struct sigaction sigchld{};
    if (sigaction(SIGCHLD, nullptr, &sigchld) != 0 || sigchld.sa_handler != SIG_DFL ||
        (sigchld.sa_flags & SA_NOCLDWAIT) != 0) return false;
    std::array<char, 4096> executable{};
    uint32_t n = executable.size();
    if (_NSGetExecutablePath(executable.data(), &n) != 0 || executable[0] != '/') return false;
    char child[] = "--child";
    std::string arg = path;
    std::string pid = std::to_string(me.pid), epoch = std::to_string(me.pid_version);
    char* argv[] = {executable.data(), child, arg.data(), pid.data(), epoch.data(), nullptr};
    char* env[] = {nullptr};
    posix_spawnattr_t attributes;
    if (posix_spawnattr_init(&attributes) != 0) return false;
    const int flags = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT);
    pid_t created = 0;
    const int status = flags == 0 ?
        posix_spawn(&created, executable.data(), nullptr, &attributes, argv, env) : flags;
    posix_spawnattr_destroy(&attributes);
    if (status != 0 || created <= 1) return false;
    pid_ = created;
    return true;
  }
  pid_t pid() const { return pid_; }
  bool Live() {
    if (pid_ <= 1) return false;
    const pid_t result = waitpid(pid_, &status_, WNOHANG);
    if (result == pid_) {
      reaped_ = true;
      pid_ = 0;
    } else if (result < 0 && errno == ECHILD) {
      pid_ = 0;
    }
    return result == 0;
  }
  bool Reap(Deadline deadline) {
    while (pid_ > 1 && Clock::now() < deadline) {
      Live();
      if (pid_ > 1) std::this_thread::sleep_for(10ms);
    }
    return reaped_;
  }
  bool Stop(Deadline deadline) {
    if (Live()) kill(pid_, SIGKILL);
    return Reap(deadline);
  }
  int exit_code() const { return reaped_ && WIFEXITED(status_) ? WEXITSTATUS(status_) : -1; }

 private:
  pid_t pid_ = 0;
  int status_ = -1;
  bool reaped_ = false;
};

template <class Integer>
bool Parse(std::string_view source, Integer& result) {
  const auto p = std::from_chars(source.data(), source.data() + source.size(), result);
  return p.ec == std::errc() && p.ptr == source.data() + source.size();
}

enum ChildResult {
  kChildOk = 0, kChildSetup = 70, kChildPidUnavailable = 71, kChildTokenUnavailable = 72,
  kChildCredUnavailable = 73, kChildPeerMismatch = 74, kChildFrame = 75, kChildClose = 76,
};

int Child(std::string_view path, std::string_view parent_pid, std::string_view parent_version) {
  const auto deadline = Clock::now() + 4s;
  const auto me = Self();
  pid_t parent = 0;
  int epoch = 0;
  UnixAddress address;
  if (!me || !Parse(parent_pid, parent) || parent <= 1 || parent != getppid() ||
      !Parse(parent_version, epoch) || epoch <= 0 || !CheckChildPath(path) ||
      !address.Set(std::string(path))) return kChildSetup;
  Fd connected(socket(AF_UNIX, SOCK_STREAM, 0));
  if (!connected.valid() || !ConfigureSocket(connected.get()) ||
      !Connect(connected.get(), address, deadline)) return kChildSetup;
  if (parent != getppid()) return kChildPeerMismatch;
  const auto proof = CheckConnected(connected.get(), *me, parent, epoch);
  if (!proof.pid_available) return kChildPidUnavailable;
  if (!proof.token_available) return kChildTokenUnavailable;
  if (!proof.cred_available) return kChildCredUnavailable;
  if (!proof.matches) return kChildPeerMismatch;
  Frame hello{};
  if (!Transfer(connected.get(), hello, false, deadline) || !ValidHello(hello)) return kChildFrame;
  hello[5] = kAck;
  hello[6] = proof.ObservationBits();  // Evidence, not an admission signal for the parent.
  if (!Transfer(connected.get(), hello, true, deadline)) return kChildFrame;
  // The parent must observe the child alive while validating ACK. Half-close
  // to expose EOF there, but stay alive until the parent closes its side.
  if (shutdown(connected.get(), SHUT_WR) != 0 ||
      !EndOfStream(connected.get(), deadline)) return kChildClose;
  return connected.Close() ? kChildOk : kChildClose;
}

int Parent() {
  const auto start = Clock::now();
  const auto deadline = start + 4s;
  const auto me = Self();
  PrivateName private_name;
  OwnChild child;
  Fd listener(me ? socket(AF_UNIX, SOCK_STREAM, 0) : -1);
  const bool prepared = listener.valid() && ConfigureSocket(listener.get()) &&
      private_name.Create() && private_name.Bind(listener.get()) && listen(listener.get(), 1) == 0;
  const bool spawned = prepared && child.Spawn(private_name.SocketPath(), *me);
  Fd connected(spawned && Ready(listener.get(), POLLIN, deadline) ?
               accept(listener.get(), nullptr, nullptr) : -1);
  const bool listener_closed = listener.Close();
  const bool name_unlinked = prepared && private_name.RemoveBoundName();
  const bool accepted = connected.valid();
  const bool configured = accepted && ConfigureSocket(connected.get());
  const ConnectedProof proof = configured && listener_closed && name_unlinked && child.Live() ?
      CheckConnected(connected.get(), *me, child.pid()) : ConnectedProof{};
  Frame hello = Hello();
  const bool sent = proof.matches && child.Live() && ValidHello(hello) &&
      Transfer(connected.get(), hello, true, deadline);
  hello[5] = kAck;
  hello[6] = kChildProofObserved;
  Frame received{};
  const bool ack = sent && Transfer(connected.get(), received, false, deadline) && hello == received;
  const bool rechecked = ack && child.Live() &&
      CheckConnected(connected.get(), *me, child.pid(), proof.pid_version).matches && child.Live();
  const bool eof = rechecked && EndOfStream(connected.get(), deadline);
  const bool connection_closed = connected.Close();
  const bool child_exited = spawned && child.Reap(start + 6s);
  const bool child_reaped = child_exited || (spawned && child.Stop(start + 7s));
  const bool path_closed = private_name.Close();
  const bool pass = ack && rechecked && eof && child_exited && child.exit_code() == kChildOk &&
      listener_closed && name_unlinked && connection_closed && path_closed;
  std::printf("{\"stage\":\"unix_peer_preflight\",\"status\":\"%s\",\"listener_ready\":%d,"
              "\"spawned\":%d,\"accepted\":%d,\"configured\":%d,"
              "\"listener_closed\":%d,\"name_unlinked\":%d,"
              "\"peer_pid_available\":%d,\"peer_token_available\":%d,\"peer_cred_available\":%d,"
              "\"parent_verified_child\":%d,\"hello_sent\":%d,\"ack_received\":%d,"
              "\"child_os_proof_bits_in_ack\":%d,\"parent_rechecked_live_child\":%d,\"eof\":%d,"
              "\"child_reaped\":%d,\"child_exit\":%d,\"connection_closed\":%d,\"path_closed\":%d,"
              "\"edits\":0}\n",
              pass ? "PASS" : "HOLD", prepared, spawned, accepted, configured, listener_closed, name_unlinked,
              proof.pid_available, proof.token_available, proof.cred_available, proof.matches, sent,
              ack, received[6], rechecked, eof, child_reaped, child.exit_code(), connection_closed, path_closed);
  return pass ? 0 : kHold;
}
}  // namespace

int main(int argc, char* argv[]) {
  if (argc == 2 && std::string_view(argv[1]) == "--preflight") return Parent();
  if (argc == 5 && std::string_view(argv[1]) == "--child") return Child(argv[2], argv[3], argv[4]);
  return 64;
}
