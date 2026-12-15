// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#pragma once

#include <memory>

#include "client/client.h"
#include "mac/swift_input_candidate/Controller.h"

namespace mozc::mac_candidate {

// Shares the send projection of an already prepared edit. There is no
// admission, opening, retry or transport discovery here.
TQTrialDelivery SendPreparedInput(client::Client* owner,
                                  client::Client::PreparedEdit* edit,
                                  const commands::Input& input,
                                  commands::Output& output);

// Consumes an existing system admission, without discovering or starting a
// peer. Missing and harness admissions produce no port and open no session.
std::unique_ptr<Connection> MakeProductPort(
    std::unique_ptr<client::AdmittedPeer> peer);

}  // namespace mozc::mac_candidate
