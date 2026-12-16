// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "mac/lifecycle_trial/UnixSessionWire.h"

#include <dirent.h>

#include <cstdlib>

#include "absl/flags/declare.h"
#include "absl/flags/flag.h"
#include "base/system_util.h"
#include "client/client.h"
#include "config/config_handler.h"
#include "data_manager/oss/oss_data_manager.h"
#include "engine/engine.h"
#include "ipc/fixed_peer_frame.h"
#include "mac/lifecycle_trial/UnixFixtureSocket.h"
#include "mac/swift_input_candidate/PreparedSessionEval.h"
#include "mac/swift_input_candidate/ProductPort.h"
#include "protocol/config.pb.h"
#include "session/session_handler.h"

ABSL_DECLARE_FLAG(int32_t, create_session_min_interval);

namespace mozc::mac_trial {
using client::AdmittedPeer;
using client::Client;
using client::PeerObservation;

// Admission handles are observations of one already matched private FD.
std::unique_ptr<AdmittedPeer> LocalHarnessProof::Mint(
    std::unique_ptr<client::FixedPeerChannel> channel, const PeerObservation& proof) {
  return AdmittedPeer::Admit(AdmittedPeer::Origin::kLocalHarness, std::move(channel), proof,
      IPC_PROTOCOL_VERSION, geteuid(), proof.endpoint.audit_session);
}

namespace {
using namespace unix_fixture;
using commands::Input;
using commands::KeyEvent;
using commands::Output;
using mac_candidate::PreparedEvalResult;
using mac_candidate::PreparedRequestKind;
namespace wire = ipc::fixed_peer_wire;
constexpr wire::Kind kInput = wire::Kind::kInput, kOutput = wire::Kind::kOutput;
constexpr size_t kLimit = 64 * 1024;
constexpr char kEvidence[] = "unix-session-observation.json";
constexpr char kAckEvidence[] = "unix-ack-observation.json";

size_t Index(UnixOperation op) { return static_cast<size_t>(op); }

std::string_view ChildMode(UnixReturnFault fault) {
  switch (fault) {
    case UnixReturnFault::kNone: return "normal";
    case UnixReturnFault::kDrop: return "lost";
    case UnixReturnFault::kWrongTicket: return "wrong-ticket";
  }
  return {};
}

std::optional<UnixOperation> Operation(const Input& input) {
  switch (mac_candidate::ClassifyPreparedRequest(input)) {
    case PreparedRequestKind::kCreate: return UnixOperation::kCreate;
    case PreparedRequestKind::kDelete: return UnixOperation::kDelete;
    case PreparedRequestKind::kOn: return UnixOperation::kOn;
    case PreparedRequestKind::kKey:
      if (input.key().has_key_code() && !input.key().has_special_key() &&
          input.key().key_code() == 'a') return UnixOperation::kLetter;
      if (input.key().has_special_key() && !input.key().has_key_code() &&
          input.key().special_key() == KeyEvent::ENTER) return UnixOperation::kReturn;
      return {};
    case PreparedRequestKind::kUnsupported: return {};
  }
  return {};
}

bool IsDataTicket(const wire::Challenge& ticket, const wire::Challenge& handshake) {
  return ticket.Valid() && ticket.generation == handshake.generation &&
      ticket.nonce != handshake.nonce;
}

bool WriteFrame(int fd, const Frame& frame, std::string bytes, Deadline deadline) {
  if (bytes.empty() || bytes.size() > kLimit) return false;
  size_t n = bytes.size();
  std::array<uint8_t, Frame{}.size() + 4> prefix{};
  std::copy(frame.begin(), frame.end(), prefix.begin());
  for (size_t i = prefix.size(); i > frame.size(); --i) {
    prefix[i - 1] = static_cast<uint8_t>(n);
    n >>= 8;
  }
  // Keep a complete framed reply ready before the reader can reject its header.
  bytes.insert(0, reinterpret_cast<const char*>(prefix.data()), prefix.size());
  return Transfer(fd, {reinterpret_cast<uint8_t*>(bytes.data()), bytes.size()}, true, deadline);
}

template <typename AcceptHeader>
std::optional<std::string> ReadFrame(int fd, Deadline deadline,
                                     const AcceptHeader& accept_header,
                                     bool* eof = nullptr, size_t* progress = nullptr) {
  Frame frame{};
  std::array<uint8_t, 4> length{};
  if (!Transfer(fd, frame, false, deadline, eof, progress) || !accept_header(frame) ||
      !Transfer(fd, length, false, deadline, eof, progress)) return {};
  size_t n = 0;
  for (uint8_t part : length) n = (n << 8) | part;
  if (n == 0 || n > kLimit) return {};
  std::string bytes(n, '\0');
  if (!Transfer(fd, {reinterpret_cast<uint8_t*>(bytes.data()), bytes.size()},
                false, deadline, eof, progress))
    return {};
  return bytes;
}

bool PrivateDirectoryFd(int fd) {
  struct stat s{};
  return fd >= 0 && fstat(fd, &s) == 0 && S_ISDIR(s.st_mode) &&
      s.st_uid == geteuid() && (s.st_mode & 07777) == 0700;
}

bool FixtureProfilePath(std::string_view path, bool child) {
  constexpr std::string_view prefix = "/private" "/tmp/titiq-swift-entry-trial.";
  if (child) {
    if (!path.ends_with("/child")) return false;
    path.remove_suffix(6);
  }
  if (!path.starts_with(prefix)) return false;
  const auto name = path.substr(prefix.size());
  if (name.empty() || name.size() > 80) return false;
  return std::all_of(name.begin(), name.end(), [](char c) {
    return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') ||
        (c >= 'A' && c <= 'Z') || c == '.' || c == '-' || c == '_';
  });
}

UnixProfileSnapshot InspectProfile(std::string_view path, bool child) {
  UnixProfileSnapshot snapshot;
  snapshot.shape = FixtureProfilePath(path, child);
  if (!snapshot.shape) return snapshot;
  Fd fd(open(std::string(path).c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
  snapshot.opened = fd.valid();
  struct stat info{};
  if (!snapshot.opened || fstat(fd.get(), &info) != 0) return snapshot;
  snapshot.directory = S_ISDIR(info.st_mode);
  snapshot.own = info.st_uid == geteuid();
  snapshot.private_mode = (info.st_mode & 07777) == 0700;
  if (!snapshot.directory || !snapshot.own || !snapshot.private_mode) return snapshot;
  const int copy = fcntl(fd.get(), F_DUPFD_CLOEXEC, 0);
  if (copy < 0) return snapshot;
  DIR* dir = fdopendir(copy);
  if (!dir) {
    close(copy);
    return snapshot;
  }
  bool empty = true;
  int error = 0;
  for (;;) {
    errno = 0;
    const auto* node = readdir(dir);
    if (!node) { error = errno; break; }
    const std::string_view name = node->d_name;
    if (name != "." && name != "..") { empty = false; break; }
  }
  snapshot.scanned = closedir(dir) == 0 && !error;
  snapshot.empty = snapshot.scanned && empty;
  return snapshot;
}

class NoLegacyFactory final : public IPCClientFactoryInterface {
 public:
  explicit NoLegacyFactory(UnixSdkObservations& seen) : seen_(seen) {}
  std::unique_ptr<IPCClientInterface> NewClient(absl::string_view) override {
    ++seen_.legacy_lookups;
    return nullptr;
  }
  std::unique_ptr<IPCClientInterface> NewClient(absl::string_view s, absl::string_view) override {
    return NewClient(s);
  }
 private:
  UnixSdkObservations& seen_;
};

class NoLegacyLauncher final : public client::ServerLauncherInterface {
 public:
  explicit NoLegacyLauncher(UnixSdkObservations& seen) : seen_(seen) {}
  bool StartServer(client::ClientInterface*) override { ++seen_.legacy_actions; return false; }
  bool ForceTerminateServer(absl::string_view) override { ++seen_.legacy_actions; return false; }
  bool WaitServer(uint32_t) override { ++seen_.legacy_actions; return false; }
  void OnFatal(ServerErrorType) override { ++seen_.legacy_actions; }
  std::string server_program() const override { return {}; }
  void set_suppress_error_dialog(bool) override {}
 private:
  UnixSdkObservations& seen_;
};

class Rig {
 public:
  explicit Rig(UnixSdkObservations& seen) : seen_(seen) {}
  ~Rig() { Finish(); }
  bool Open(const std::string& profile, std::string_view mode) {
    const auto me = Self();
    if (!me) return false;
    local_ = *me;
    const auto limit = Clock::now() + 4s;
    Fd listener(socket(AF_UNIX, SOCK_STREAM, 0));
    if (!listener.valid() || !ConfigureSocket(listener.get()) || !name_.Create() ||
        !name_.Bind(listener.get()) || listen(listener.get(), 1) != 0) return false;
    const std::array<std::string, 2> args{profile, std::string(mode)};
    // No activation request here. Confirm the actual same-process AppKit
    // state again immediately before starting the isolated child.
    NSApplication* app = NSApp;
    seen_.prohibited_and_inactive_before_spawn = app &&
        app.activationPolicy == NSApplicationActivationPolicyProhibited && !app.active;
    if (!seen_.prohibited_and_inactive_before_spawn ||
        !child_.Spawn(name_.SocketPath(), *me, "--unix-session-child", args, true)) return false;
    ++seen_.spawns;
    if (!Ready(listener.get(), POLLIN, limit)) return false;
    fd_ = std::make_unique<Fd>(accept(listener.get(), nullptr, nullptr));
    if (!fd_->valid()) return false;
    ++seen_.accepts;
    if (!listener.Close() || !name_.RemoveBoundName() || !ConfigureSocket(fd_->get()) ||
        !child_.Live()) return false;
    const auto proof = CheckConnected(fd_->get(), local_, child_.pid());
    if (!proof.matches) return false;
    version_ = proof.pid_version;
    hello_ = Hello();
    const Frame expected = FixtureAck(hello_, kChildProofObserved);
    Frame actual{};
    seen_.hello_sent = Fresh() && ValidHello(hello_) &&
        Transfer(fd_->get(), hello_, true, limit, nullptr, &seen_.hello_bytes);
    if (!seen_.hello_sent) return false;
    IoObservation ack_read;
    const bool received = Transfer(fd_->get(), actual, false, limit, nullptr, nullptr, &ack_read);
    seen_.ack_bytes = ack_read.bytes;
    seen_.ack_poll_result = ack_read.poll_result;
    seen_.ack_poll_error = ack_read.poll_error;
    seen_.ack_poll_events = ack_read.poll_events;
    seen_.ack_transfer_result = ack_read.transfer_result;
    seen_.ack_transfer_error = ack_read.transfer_error;
    seen_.ack_matches = received && actual == expected;
    seen_.peer_after_ack = seen_.ack_matches && Fresh();
    if (!seen_.peer_after_ack) return false;
    const auto challenge = wire::ExtractChallenge(hello_);
    bound_ = PeerObservation{
        {challenge.generation, local_.user, static_cast<uint32_t>(local_.audit_session),
         static_cast<uint64_t>(version_), false},
        {IPC_PROTOCOL_VERSION, challenge.generation, challenge.nonce}};
    return true;
  }

  std::optional<PeerObservation> Observe() { return Fresh() ? bound_ : std::nullopt; }
  std::optional<client::PeerReply> Once(const client::PeerRequest& request,
                                       absl::string_view bytes, absl::Duration timeout) {
    Input input;
    if (!bound_ || request.generation != bound_->generation || !request.sequence ||
        bytes.empty() || bytes.size() > kLimit || !input.ParseFromString(std::string(bytes))) return {};
    const auto op = Operation(input);
    if (!op) {
      ++seen_.unsupported_calls;
      return {};
    }
    ++seen_.attempted[Index(*op)];
    const auto end = Clock::now() + std::chrono::milliseconds(
        std::clamp<int64_t>(absl::ToInt64Milliseconds(timeout), 1, 2000));
    // One fresh data ticket at the actual send path, not the HELLO challenge.
    // Any failure here returns through the existing unknown/retire path.
    const auto handshake = wire::ExtractChallenge(hello_);
    wire::Challenge ticket{handshake.generation, {}};
    arc4random_buf(ticket.nonce.data(), ticket.nonce.size() * sizeof(uint64_t));
    if (!IsDataTicket(ticket, handshake) ||
        !WriteFrame(fd_->get(), wire::Encode(kInput, ticket, request.sequence),
                    std::string(bytes), end)) {
      Retire();
      return {};
    }
    ++seen_.sent[Index(*op)];
    bool eof = false;
    size_t returned = 0;
    const Frame expected = wire::Encode(kOutput, ticket, request.sequence);
    auto reply = ReadFrame(fd_->get(), end, [&](const Frame& frame) {
      const bool matches = frame == expected;
      if (*op == UnixOperation::kReturn) seen_.return_header_mismatch = !matches;
      return matches;
    }, &eof, &returned);
    if (*op == UnixOperation::kReturn) seen_.return_reply_bytes = returned;
    if (!reply || !Fresh() || Clock::now() >= end) {
      if (*op == UnixOperation::kReturn && eof) seen_.return_peer_eof = true;
      Retire();
      return {};
    }
    ++seen_.replied[Index(*op)];
    return client::PeerReply{*bound_, request.sequence, std::move(*reply)};
  }

  void Finish() {
    if (finished_) return;
    finished_ = true;
    const bool closed = !fd_ || fd_->Close();
    seen_.endpoint_closed = closed && close_ok_;
    if (seen_.spawns) {
      seen_.child_reaped = child_.Reap(Clock::now() + 2s);
      if (!seen_.child_reaped) seen_.child_reaped = child_.Stop(Clock::now() + 1s);
      seen_.child_exit = child_.exit_code();
    }
    seen_.path_closed = name_.Close();
  }

 private:
  void Retire() {
    seen_.retired_fd = true;
    if (fd_ && !fd_->Close()) close_ok_ = false;
  }
  bool Fresh() {
    return fd_ && fd_->valid() && child_.Live() &&
        CheckConnected(fd_->get(), local_, child_.pid(), version_).matches && child_.Live();
  }
  UnixSdkObservations& seen_;
  PrivateName name_;
  OwnChild child_;
  std::unique_ptr<Fd> fd_;
  Identity local_{};
  int version_ = 0;
  Frame hello_{};
  std::optional<PeerObservation> bound_;
  bool finished_ = false, close_ok_ = true;
};

class Channel final : public client::FixedPeerChannel {
 public:
  explicit Channel(Rig& rig) : rig_(rig) {}
  std::optional<PeerObservation> Observe() const override { return rig_.Observe(); }
  std::optional<client::PeerReply> SendOnce(const client::PeerRequest& request,
                                            absl::string_view bytes, absl::Duration timeout) override {
    return rig_.Once(request, bytes, timeout);
  }
 private:
  Rig& rig_;
};

class Endpoint final : public mac_candidate::Connection {
 public:
  Endpoint(std::string profile, UnixReturnFault fault, UnixSdkObservations& seen)
      : seen_(seen), profile_(std::move(profile)), fault_(fault), rig_(seen), trap_(seen) {}
  ~Endpoint() override {
    // The bound channel borrows rig_; a healthy edit closes before the FD.
    prepared_port_.reset();
    rig_.Finish();
  }

  uint64_t Open() override {
    if (++seen_.opens != 1 || !rig_.Open(profile_, ChildMode(fault_))) return 0;
    const auto proof = rig_.Observe();
    if (!proof) return 0;
    auto owner = std::make_unique<Client>();
    owner->SetIPCClientFactory(&trap_);
    owner->SetServerLauncher(std::make_unique<NoLegacyLauncher>(seen_));
    owner->set_timeout(absl::Milliseconds(1500));
    auto receipt = Client::EditDelivery::kNotSent;
    const auto before = seen_.attempted;
    auto product_peer = LocalHarnessProof::Mint(std::make_unique<Channel>(rig_), *proof);
    seen_.product_admitted_harness = product_peer != nullptr;
    if (!product_peer) return 0;
    auto product = owner->OpenPreparedEdit(std::move(product_peer), receipt);
    seen_.product_rejected = !product && receipt == Client::EditDelivery::kNotSent && before == seen_.attempted;
    if (!seen_.product_rejected) return 0;

    auto local_peer = LocalHarnessProof::Mint(std::make_unique<Channel>(rig_), *proof);
    uint64_t session = 0;
    prepared_port_ = LocalHarnessProof::OpenPreparedPort(
        std::move(owner), std::move(local_peer), receipt, session);
    seen_.shared_opened = prepared_port_ && session && receipt == Client::EditDelivery::kReply;
    return seen_.shared_opened ? session : 0;
  }

  TQTrialDelivery Send(const Input& input, Output& output) override {
    ++seen_.sdk_attempts;
    if (!prepared_port_) {
      output.Clear();
      return seen_.delivery = TQTrialDeliveryNotSent;
    }
    const auto delivery = prepared_port_->Send(input, output);
    if (delivery != TQTrialDeliveryReply && output.ByteSizeLong()) {
      seen_.invalid_output_published = true;
    }
    return seen_.delivery = delivery;
  }

 private:
  UnixSdkObservations& seen_;
  const std::string profile_;
  const UnixReturnFault fault_;
  Rig rig_;
  NoLegacyFactory trap_;
  std::unique_ptr<mac_candidate::Connection> prepared_port_;
};

std::unique_ptr<Engine> EngineForFixture(const std::string& profile) {
  SystemUtil::SetUserProfileDirectory(profile);
  absl::SetFlag(&FLAGS_create_session_min_interval, 0);
  auto options = config::ConfigHandler::GetCopiedConfig();
  options.set_session_keymap(config::Config::MACOS);
  options.set_incognito_mode(true);
  options.set_use_dictionary_suggest(false);
  options.set_use_history_suggest(false);
  options.set_use_live_conversion(false);
  options.set_use_zenz_live_correction(false);
  config::ConfigHandler::SetConfig(options);
  auto engine = Engine::CreateEngine(std::make_unique<const oss::OssDataManager>());
  return engine.ok() ? std::move(engine).value() : nullptr;
}

struct ChildEvidence {
  UnixCounts received{}, eval{}, replies{};
  bool empty = false, valid_return = false, same_session = false, dropped = false;
  bool wrong_ticket_sent = false;
  int set_request_seen = 0, unexpected = 0;
  bool Record(int profile, bool lost) const {
    Fd fd(openat(profile, kEvidence, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_WRONLY, 0600));
    if (!fd.valid()) return false;
    char line[640]{};
    const int length = std::snprintf(line, sizeof(line),
      "{\"side\":\"child\",\"lost\":%d,\"empty_profile\":%d,\"received\":[%d,%d,%d,%d,%d],"
      "\"evaluated\":[%d,%d,%d,%d,%d],\"replied\":[%d,%d,%d,%d,%d],\"valid_return\":%d,"
      "\"same_session\":%d,\"dropped_return\":%d,\"wrong_ticket_sent\":%d,"
      "\"set_request\":%d,\"unexpected_inputs\":%d}\n",
      lost, empty, received[0], received[1], received[2], received[3], received[4],
      eval[0], eval[1], eval[2], eval[3], eval[4], replies[0], replies[1], replies[2],
      replies[3], replies[4], valid_return, same_session, dropped, wrong_ticket_sent,
      set_request_seen, unexpected);
    return length > 0 && static_cast<size_t>(length) < sizeof(line) &&
        write(fd.get(), line, length) == length && fd.Close();
  }
};

bool EvaluateSession(int fd, SessionHandler& handler, const Frame& hello, const Identity& self,
                     pid_t parent, int version, UnixReturnFault fault, ChildEvidence& log) {
  constexpr std::array expected{UnixOperation::kCreate, UnixOperation::kOn, UnixOperation::kLetter,
                                UnixOperation::kReturn, UnixOperation::kDelete};
  uint64_t actual_session = 0, seq = 0;
  const auto handshake = wire::ExtractChallenge(hello);
  const auto limit = Clock::now() + 6s;
  for (const auto current : expected) {
    ++seq;
    if (parent != getppid() || !CheckConnected(fd, self, parent, version).matches) return false;
    wire::Challenge ticket{};
    const auto request = ReadFrame(fd, limit, [&](const Frame& frame) {
      ticket = wire::ExtractChallenge(frame);
      return IsDataTicket(ticket, handshake) && frame == wire::Encode(kInput, ticket, seq);
    });
    if (!request || parent != getppid() || !CheckConnected(fd, self, parent, version).matches ||
        Clock::now() >= limit) return false;
    commands::Command command;
    auto* input = command.mutable_input();
    if (!input->ParseFromString(*request)) {
      ++log.unexpected;
      return false;
    }
    if (input->type() == Input::SET_REQUEST) ++log.set_request_seen;
    if (Operation(*input) != current) {
      ++log.unexpected;
      return false;
    }
    const size_t op = Index(current);
    ++log.received[op];
    const auto evaluation = mac_candidate::EvaluatePreparedRequest(handler, actual_session, command);
    if (evaluation == PreparedEvalResult::kRejectedBeforeEval ||
        evaluation == PreparedEvalResult::kEngineRejected) return false;
    ++log.eval[op];
    if (evaluation != PreparedEvalResult::kReply) return false;
    const auto& output = command.output();
    if (current == UnixOperation::kCreate) actual_session = output.id();
    if (current == UnixOperation::kReturn) {
      log.valid_return = output.has_consumed() && output.consumed() &&
          output.has_result() && output.result().type() == commands::Result::STRING &&
          output.result().value() == "あ";
      log.same_session = input->id() == actual_session && output.id() == actual_session;
      if (!log.valid_return || !log.same_session) return false;
      if (fault == UnixReturnFault::kDrop) {
        log.dropped = true;
        return true;  // no Return frame and no handling of further commands.
      }
    }
    const bool wrong_ticket = current == UnixOperation::kReturn &&
        fault == UnixReturnFault::kWrongTicket;
    if (wrong_ticket) {
      ticket.nonce[0] ^= 1;  // Change only the ticket, never the real Session output.
      if (!IsDataTicket(ticket, handshake)) return false;
    }
    std::string bytes;
    if (!output.SerializeToString(&bytes) ||
        !WriteFrame(fd, wire::Encode(kOutput, ticket, seq), std::move(bytes), limit)) return false;
    ++log.replies[op];
    if (wrong_ticket) {
      log.wrong_ticket_sent = true;
      return EndOfStream(fd, limit);  // No later request or cleanup command is accepted.
    }
  }
  // Healthy DELETE was verified while this process still owns the old FD.
  // Remain alive until the parent finishes checking the final response.
  return EndOfStream(fd, limit);
}
}  // namespace

UnixProfileSnapshot InspectUnixProfileRoot(std::string_view root) {
  return InspectProfile(root, false);
}

std::optional<UnixProfiles> PrepareUnixProfiles(std::string_view root, UnixProfileSetup* trace) {
  UnixProfileSetup local;
  UnixProfileSetup& bits = trace ? *trace : local;
  bits = {};
  bits.usable_before = InspectUnixProfileRoot(root).Usable();
  if (!bits.usable_before) return {};
  Fd dir(open(std::string(root).c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
  bits.checked_directory = PrivateDirectoryFd(dir.get());
  if (!bits.checked_directory) return {};
  bits.tried_parent = true;
  bits.made_parent = mkdirat(dir.get(), "parent", 0700) == 0;
  if (!bits.made_parent) {
    bits.parent_error = errno;
    return {};
  }
  bits.tried_child = true;
  bits.made_child = mkdirat(dir.get(), "child", 0700) == 0;
  if (!bits.made_child) {
    bits.child_error = errno;
    return {};
  }
  return UnixProfiles{std::string(root) + "/parent", std::string(root) + "/child"};
}

bool RunUnixAckDiagnostics(const std::string& child_profile, UnixSdkObservations& seen) {
  Rig rig(seen);
  const bool ready = rig.Open(child_profile, "ack-only");
  rig.Finish();
  return ready;
}

bool ProductPortRejectsNoAdmission() {
  return !mac_candidate::MakeProductPort(nullptr);
}

bool ProductPortRejectsLocalPeer(const std::string& child_profile, UnixSdkObservations& seen) {
  Rig rig(seen);
  if (rig.Open(child_profile, "ack-only")) {
    const auto proof = rig.Observe();
    auto peer = proof ? LocalHarnessProof::Mint(std::make_unique<Channel>(rig), *proof) : nullptr;
    seen.product_admitted_harness = peer != nullptr;
    seen.product_rejected = peer && !mac_candidate::MakeProductPort(std::move(peer));
  }
  rig.Finish();
  return seen.product_rejected && seen.endpoint_closed && seen.child_reaped &&
      seen.path_closed && seen.child_exit == 0 && seen.spawns == 1 && seen.accepts == 1 &&
      seen.attempted == UnixCounts{} && seen.sent == UnixCounts{} && seen.replied == UnixCounts{} &&
      seen.unsupported_calls == 0 && seen.sdk_attempts == 0;
}

std::unique_ptr<mac_candidate::Connection> MakeUnixSessionProbe(
    const std::string& child_profile, UnixReturnFault fault, UnixSdkObservations& seen) {
  return std::make_unique<Endpoint>(child_profile, fault, seen);
}

namespace {
bool HasPrivateStdio() {
  struct stat dev_null{};
  if (stat("/dev/null", &dev_null) != 0 || !S_ISCHR(dev_null.st_mode)) return false;
  for (int fd = STDIN_FILENO; fd <= STDERR_FILENO; ++fd) {
    struct stat info{};
    const int open_flags = fcntl(fd, F_GETFL);
    if (open_flags < 0 || fstat(fd, &info) != 0 || !S_ISCHR(info.st_mode) ||
        info.st_dev != dev_null.st_dev || info.st_ino != dev_null.st_ino ||
        info.st_rdev != dev_null.st_rdev ||
        (open_flags & O_ACCMODE) != (fd == STDIN_FILENO ? O_RDONLY : O_WRONLY)) return false;
  }
  return true;
}

struct ChildAckEvidence {
  bool private_stdio = false, safe_fd = false, peer = false, hello = false, engine = false;
  bool same_fd = false, peer_after_engine = false, ack_sent = false, peer_eof = false, fd_closed = false;
  size_t hello_bytes = 0;
  IoObservation write{};
  bool Record(int profile, int code) const {
    Fd fd(openat(profile, kAckEvidence, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_WRONLY, 0600));
    if (!fd.valid()) return false;
    char raw[900]{};
    const int n = std::snprintf(raw, sizeof(raw),
      "{\"side\":\"child\",\"mode\":\"ack_only\",\"exit\":%d,"
      "\"private_stdio\":%d,\"socket_fd_gt_2\":%d,\"verified_peer\":%d,"
      "\"hello_valid\":%d,\"hello_bytes\":%zu,\"engine_ready\":%d,\"same_socket_after_engine\":%d,"
      "\"peer_after_engine\":%d,\"ack_sent\":%d,\"ack_bytes\":%zu,\"ack_poll_result\":%d,"
      "\"ack_poll_error\":%d,\"ack_poll_events\":%d,\"ack_transfer_result\":%zd,"
      "\"ack_transfer_error\":%d,\"ack_deadline_elapsed\":%d,\"peer_eof\":%d,\"fd_closed\":%d,"
      "\"create_commands\":0,\"on_commands\":0,\"sdk_inputs\":0,\"edits\":0}\n",
      code, private_stdio, safe_fd, peer, hello, hello_bytes, engine, same_fd, peer_after_engine, ack_sent,
      write.bytes, write.poll_result, write.poll_error, write.poll_events, write.transfer_result,
      write.transfer_error, write.deadline_elapsed, peer_eof, fd_closed);
    return n > 0 && static_cast<size_t>(n) < sizeof(raw) &&
        ::write(fd.get(), raw, n) == n && fd.Close();
  }
};
}  // namespace

int RunUnixSessionChild(std::string_view socket_path, std::string_view parent_arg,
                        std::string_view version_arg, std::string_view profile_arg, std::string_view mode) {
  const auto start = Clock::now();
  const auto deadline = start + 4s;
  const auto me = Self();
  pid_t parent = 0;
  int version = 0;
  const std::string profile(profile_arg);
  UnixAddress address;
  const bool ack_only = mode == "ack-only";
  std::optional<UnixReturnFault> fault;
  for (const auto candidate : std::array{UnixReturnFault::kNone, UnixReturnFault::kDrop,
                                        UnixReturnFault::kWrongTicket}) {
    if (mode == ChildMode(candidate)) fault = candidate;
  }
  if ((!ack_only && !fault) || !me || !Parse(parent_arg, parent) || parent <= 1 ||
      parent != getppid() || !Parse(version_arg, version) || version <= 0 ||
      !CheckChildPath(socket_path) || !address.Set(std::string(socket_path)) ||
      !InspectProfile(profile, true).Usable()) return 70;
  const std::string base = profile.substr(0, profile.size() - 6);
  Fd base_fd(open(base.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
  if (!PrivateDirectoryFd(base_fd.get())) return 71;
  Fd profile_fd(openat(base_fd.get(), "child", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
  if (!PrivateDirectoryFd(profile_fd.get())) return 71;
  ChildAckEvidence ack_evidence;
  ack_evidence.private_stdio = HasPrivateStdio();
  Fd fd(ack_evidence.private_stdio ? socket(AF_UNIX, SOCK_STREAM, 0) : -1);
  const auto end_ack_diagnostic = [&](int requested) {
    ack_evidence.fd_closed = fd.Close();
    const int code = ack_evidence.fd_closed ? requested : 76;
    return ack_evidence.Record(profile_fd.get(), code) ? code : 77;
  };
  ack_evidence.safe_fd = fd.get() > STDERR_FILENO;
  if (!ack_evidence.safe_fd || !ConfigureSocket(fd.get()) || !Connect(fd.get(), address, deadline) ||
      parent != getppid()) return ack_only ? end_ack_diagnostic(72) : 72;
  const auto proof = CheckConnected(fd.get(), *me, parent, version);
  ack_evidence.peer = proof.matches;
  Frame hello{};
  ack_evidence.hello = proof.matches &&
      Transfer(fd.get(), hello, false, deadline, nullptr, &ack_evidence.hello_bytes) && ValidHello(hello);
  if (!ack_evidence.hello) return ack_only ? end_ack_diagnostic(73) : 73;
  struct stat before{}, after{};
  const bool socket_before = fstat(fd.get(), &before) == 0 && S_ISSOCK(before.st_mode);
  auto engine = EngineForFixture(profile);
  ack_evidence.engine = engine != nullptr;
  if (!engine) return ack_only ? end_ack_diagnostic(74) : 74;
  SessionHandler handler(std::move(engine));
  ack_evidence.same_fd = socket_before && fstat(fd.get(), &after) == 0 &&
      S_ISSOCK(after.st_mode) && SameNode(before, after);
  ack_evidence.peer_after_engine = ack_evidence.same_fd && parent == getppid() &&
      CheckConnected(fd.get(), *me, parent, version).matches;
  Frame ack = FixtureAck(hello, proof.ObservationBits());
  ack_evidence.ack_sent = ack_evidence.peer_after_engine &&
      Transfer(fd.get(), ack, true, deadline, nullptr, nullptr, &ack_evidence.write);
  if (ack_only) {
    // A non-edit diagnostic: only HELLO/ACK, then the parent closes.
    // A byte of any later command makes this fail, rather than evaluating it.
    ack_evidence.peer_eof = ack_evidence.ack_sent && EndOfStream(fd.get(), deadline);
    return end_ack_diagnostic(ack_evidence.peer_eof ? 0 : 75);
  }
  if (!ack_evidence.ack_sent) return 75;
  ChildEvidence notes;
  notes.empty = true;
  const bool success = EvaluateSession(fd.get(), handler, hello, *me, parent, version, *fault, notes);
  // Lost case: persist only counters/booleans before closing the socket.
  // The parent runtime authority never sees this separate evidence file.
  const bool written = notes.Record(profile_fd.get(), *fault == UnixReturnFault::kDrop);
  const bool closed = fd.Close();
  return success && written && closed ? 0 : 76;
}
}  // namespace mozc::mac_trial
