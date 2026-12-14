// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "zenz_scorer/package_probe.h"

#include <sys/socket.h>

#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <iostream>
#include <string>
#include <string_view>
#include <vector>

#include "zenz/zenz_token_info.h"
#include "zenz/zenz_wire_protocol.h"

namespace mozc::zenz_scorer {
namespace {

constexpr std::string_view kTarget = "テスト";
constexpr std::string_view kPrompt = "\uEE02\uEE00テスト\uEE01";

bool WriteAll(int fd, const void *data, size_t size) {
  const auto *current = static_cast<const uint8_t *>(data);
  size_t remaining = size;

  while (remaining > 0) {
    const ssize_t written = ::send(fd, current, remaining, 0);
    if (written > 0) {
      current += written;
      remaining -= static_cast<size_t>(written);
      continue;
    }
    if (written < 0 && errno == EINTR) {
      continue;
    }
    return false;
  }

  return true;
}

bool ReadAll(int fd, void *data, size_t size) {
  auto *current = static_cast<uint8_t *>(data);
  size_t remaining = size;

  while (remaining > 0) {
    const ssize_t received = ::recv(fd, current, remaining, 0);
    if (received > 0) {
      current += received;
      remaining -= static_cast<size_t>(received);
      continue;
    }
    if (received < 0 && errno == EINTR) {
      continue;
    }
    return false;
  }

  return true;
}

bool MatchesTarget(std::string_view encoded) {
  std::vector<zenz::ZenzTokenInfo> tokens;
  if (!zenz::DecodeZenzTokenInfo(encoded, &tokens) || tokens.empty() ||
      !tokens.back().bytes.empty()) {
    return false;
  }
  tokens.pop_back();  // Exactly one end-of-text entry, after the whole target.
  std::string_view remaining = kTarget;
  for (const auto& token : tokens) {
    // A token may contain only part of a UTF-8 character.
    if (token.bytes.empty() || !remaining.starts_with(token.bytes)) {
      return false;
    }
    remaining.remove_prefix(token.bytes.size());
  }
  return remaining.empty();
}

}  // namespace

bool VerifyPackagedScorer(int fd) {
  zenz::ZenzWireRequestHeader request = {};
  request.magic = zenz::kZenzWireMagic;
  request.version = zenz::kZenzWireVersionVerify;
  request.kind = zenz::kZenzWireKindRequest;
  request.generation = kProbeGeneration;
  request.timeout_msec = kProbeTimeoutMsec;
  request.prompt_size = kPrompt.size();
  const zenz::ZenzWireVerifyHeader verify = {kTarget.size()};
  if (!WriteAll(fd, &request, sizeof(request)) ||
      !WriteAll(fd, &verify, sizeof(verify)) ||
      !WriteAll(fd, kPrompt.data(), kPrompt.size()) ||
      !WriteAll(fd, kTarget.data(), kTarget.size())) {
    std::cerr << "Failed to write sentence check\n";
    return false;
  }

  zenz::ZenzWireResponseHeader reply = {};
  if (!ReadAll(fd, &reply, sizeof(reply)) ||
      reply.magic != request.magic || reply.version != request.version ||
      reply.kind != zenz::kZenzWireKindResponse ||
      reply.generation != request.generation) {
    std::cerr << "Invalid sentence check response header\n";
    return false;
  }
  std::cout << "Response status = " << reply.status << '\n';
  if (reply.status != zenz::kZenzWireStatusOk) {
    return false;
  }

  zenz::ZenzWireTokenInfoHeader info = {};
  if (reply.value_size != 0 || reply.debug_size > 64 * 1024 ||
      !ReadAll(fd, &info, sizeof(info)) || info.token_info_size == 0 ||
      info.token_info_size > zenz::kZenzWireMaxTokenInfoBytes) {
    std::cerr << "Invalid sentence check payload sizes\n";
    return false;
  }
  std::string debug(reply.debug_size, '\0');
  std::string encoded(info.token_info_size, '\0');
  if (!ReadAll(fd, debug.data(), debug.size()) ||
      !ReadAll(fd, encoded.data(), encoded.size()) || !MatchesTarget(encoded)) {
    std::cerr << "Invalid tokens, sentence or end-of-text marker\n";
    return false;
  }
  std::cout << "Sentence and end-of-text marker = PASS\n";
  return true;
}

}  // namespace mozc::zenz_scorer
