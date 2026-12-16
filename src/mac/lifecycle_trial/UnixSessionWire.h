// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#pragma once

#include <array>
#include <memory>
#include <optional>
#include <string>
#include <string_view>

#include "mac/swift_input_candidate/Controller.h"

namespace mozc::mac_trial {
enum class UnixReturnFault { kNone, kDrop, kWrongTicket };
enum class UnixOperation { kCreate, kOn, kLetter, kReturn, kDelete, kCount };
using UnixCounts = std::array<int, static_cast<size_t>(UnixOperation::kCount)>;

struct UnixSdkObservations {
  UnixCounts attempted{}, sent{}, replied{};
  int sdk_attempts = 0, opens = 0, spawns = 0, accepts = 0, legacy_lookups = 0, legacy_actions = 0;
  size_t return_reply_bytes = 0, hello_bytes = 0, ack_bytes = 0;
  int ack_poll_result = -2, ack_poll_error = 0, ack_poll_events = 0;
  ptrdiff_t ack_transfer_result = -2;
  int ack_transfer_error = 0;
  bool hello_sent = false, ack_matches = false, peer_after_ack = false;
  int unsupported_calls = 0;
  bool product_admitted_harness = false, product_rejected = false, shared_opened = false;
  bool invalid_output_published = false, return_peer_eof = false, retired_fd = false;
  bool return_header_mismatch = false;
  bool prohibited_and_inactive_before_spawn = false;
  bool endpoint_closed = false, child_reaped = false, path_closed = false;
  int child_exit = -1;
  TQTrialDelivery delivery = TQTrialDeliveryNotSent;
};

struct UnixProfileSnapshot {
  bool shape = false, opened = false, directory = false, own = false, private_mode = false;
  bool scanned = false, empty = false;
  bool Usable() const { return shape && opened && directory && own && private_mode && scanned && empty; }
};
UnixProfileSnapshot InspectUnixProfileRoot(std::string_view root);

struct UnixProfiles {
  std::string parent, child;
};
struct UnixProfileSetup {
  bool usable_before = false, checked_directory = false;
  bool tried_parent = false, made_parent = false, tried_child = false, made_child = false;
  int parent_error = 0, child_error = 0;
};
std::optional<UnixProfiles> PrepareUnixProfiles(std::string_view root, UnixProfileSetup* trace = nullptr);
bool RunUnixAckDiagnostics(const std::string& child_profile, UnixSdkObservations& seen);
bool ProductPortRejectsNoAdmission();
bool ProductPortRejectsLocalPeer(const std::string& child_profile, UnixSdkObservations& seen);
std::unique_ptr<mac_candidate::Connection> MakeUnixSessionProbe(
    const std::string& child_profile, UnixReturnFault fault, UnixSdkObservations& seen);
int RunUnixSessionChild(std::string_view socket, std::string_view parent, std::string_view version,
                        std::string_view child_profile, std::string_view mode);
}  // namespace mozc::mac_trial
