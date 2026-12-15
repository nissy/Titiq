// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#pragma once

#include <memory>

namespace mozc::client {
class AdmittedPeer;
}  // namespace mozc::client

namespace mozc::mac_candidate {
class Connection;

// Consumes an existing system admission, without discovering or starting a
// peer. Missing and harness admissions produce no port and open no session.
std::unique_ptr<Connection> MakeProductPort(
    std::unique_ptr<client::AdmittedPeer> peer);

}  // namespace mozc::mac_candidate
