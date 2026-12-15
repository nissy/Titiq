// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "ipc/fixed_peer_frame.h"

#include <array>
#include <chrono>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <initializer_list>
#include <span>

namespace {
using namespace std::chrono_literals;
namespace wire = mozc::ipc::fixed_peer_wire;

constexpr wire::Challenge kKnown{0x0102030405060708,
                                 {0x1011121314151617, 0x2021222324252627}};
constexpr wire::Frame kGoldenHello{
    'T', 'Q', 'P', 'F', 1, 1, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8,
    0, 0, 0, 0, 0, 0, 0, 1, 16, 17, 18, 19, 20, 21, 22, 23,
    32, 33, 34, 35, 36, 37, 38, 39};
static_assert(wire::Encode(wire::Kind::kHello, kKnown, 1) == kGoldenHello);
static_assert(wire::ValidHello(kGoldenHello));
static_assert(wire::ExtractChallenge(kGoldenHello).generation == kKnown.generation);
static_assert(wire::ExtractChallenge(kGoldenHello).nonce == kKnown.nonce);
constexpr auto kAck = wire::Encode(wire::Kind::kAck, kKnown, 1);
constexpr wire::Deadline kNow{};
constexpr auto kExpires = kNow + 1s;
static_assert(wire::MatchesLiveAck(kAck, kKnown, kNow, kExpires));
static_assert(!wire::MatchesLiveAck(kAck, kKnown, kExpires, kExpires));

void Check(bool pass, const char* message) {
  if (!pass) {
    std::fprintf(stderr, "FAIL %s\n", message);
    std::exit(1);
  }
}
}  // namespace

int main() {
  auto valid = [](std::span<const uint8_t> bytes) {
    return wire::MatchesLiveAck(bytes, kKnown, kNow, kExpires);
  };

  auto data = wire::Encode(wire::Kind::kInput, kKnown, 1);
  Check(data[wire::kSequenceOffset + 7] == 1 && !valid(data),
        "edit and handshake share first sequence but not kind");
  Check(valid(kAck) && !valid(std::span(kAck).first(39)), "complete 40-byte ACK only");
  std::array<uint8_t, 41> over{};
  for (size_t i = 0; i < kAck.size(); ++i) over[i] = kAck[i];
  Check(!valid(over), "extra byte not accepted as the same frame");

  for (size_t offset : {size_t{0}, size_t{4}, wire::kKindOffset, size_t{7},
                        wire::kGenerationOffset, wire::kSequenceOffset + 7,
                        wire::kChallengeOffset + 15}) {
    auto altered = kAck;
    altered[offset] ^= 1;
    Check(!valid(altered), "prefix, format, kind, reserved, generation, sequence and nonce are exact");
  }
  auto fixture = kAck;
  fixture[wire::kObservationOffset] = 15;
  Check(!valid(fixture), "fixture marker is not product ACK");
  const wire::Challenge no_generation{0, kKnown.nonce};
  const wire::Challenge no_nonce{kKnown.generation, {0, 0}};
  for (const auto& invalid : {no_generation, no_nonce}) {
    Check(!wire::ValidHello(wire::Encode(wire::Kind::kHello, invalid, 1)) &&
              !wire::MatchesLiveAck(wire::Encode(wire::Kind::kAck, invalid, 1),
                                    invalid, kNow, kExpires),
          "empty generation or nonce is never accepted");
  }
  Check(wire::MatchesLiveAck(kAck, kKnown, kExpires - 1ms, kExpires) &&
            !wire::MatchesLiveAck(kAck, kKnown, kExpires, kExpires) &&
            !wire::MatchesLiveAck(kAck, kKnown, kExpires + 1ms, kExpires),
        "monotonic deadline has no equality or late grace");
  std::puts("PASS TQPF frame and expiration only (no transport or admission)");
}
