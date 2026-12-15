// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
//
// Standalone no-editor preflight. The only data are HELLO and ACK.
#include "mac/lifecycle_trial/UnixFixtureSocket.h"

namespace {
using namespace mozc::mac_trial::unix_fixture;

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
