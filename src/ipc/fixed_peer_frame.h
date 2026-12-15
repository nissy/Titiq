// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_IPC_FIXED_PEER_FRAME_H_
#define MOZC_IPC_FIXED_PEER_FRAME_H_

#include <array>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <span>

namespace mozc::ipc::fixed_peer_wire {

// TQPF v1 is a 40-byte layout, not an ABI struct. A frame is protocol data,
// never evidence of a signed process, a trusted socket, or delivery.
using Frame = std::array<uint8_t, 40>;
using Clock = std::chrono::steady_clock;
using Deadline = Clock::time_point;
constexpr uint8_t kVersion = 1;
enum class Kind : uint8_t { kHello = 1, kAck = 2, kInput = 3, kOutput = 4 };
constexpr size_t kKindOffset = 5;
constexpr size_t kObservationOffset = 6;
constexpr size_t kGenerationOffset = 8;
constexpr size_t kSequenceOffset = 16;
constexpr size_t kChallengeOffset = 24;
static_assert(kChallengeOffset + 16 == Frame{}.size());
// HELLO/ACK is a separate kind domain. The first Input can also be seq 1.
constexpr uint64_t kHandshakeSequence = 1;

struct Challenge {
  uint64_t generation;
  std::array<uint64_t, 2> nonce;
  constexpr bool Valid() const {
    return generation != 0 && (nonce[0] != 0 || nonce[1] != 0);
  }
};

namespace internal {

template <size_t Offset>
constexpr uint64_t Read64(const Frame& frame) {
  static_assert(Offset + 8 <= Frame{}.size());
  uint64_t value = 0;
  for (size_t i = 0; i < 8; ++i) value = (value << 8) | frame[Offset + i];
  return value;
}

template <size_t Offset>
constexpr void Write64(Frame& frame, uint64_t value) {
  static_assert(Offset + 8 <= Frame{}.size());
  for (size_t i = 8; i > 0; --i) {
    frame[Offset + i - 1] = static_cast<uint8_t>(value);
    value >>= 8;
  }
}

}  // namespace internal

constexpr Challenge ExtractChallenge(const Frame& frame) {
  return {internal::Read64<kGenerationOffset>(frame),
          {internal::Read64<kChallengeOffset>(frame),
           internal::Read64<kChallengeOffset + 8>(frame)}};
}

constexpr Frame Encode(Kind kind, const Challenge& challenge,
                       uint64_t sequence) {
  Frame frame{'T', 'Q', 'P', 'F', kVersion, static_cast<uint8_t>(kind), 0, 0};
  internal::Write64<kGenerationOffset>(frame, challenge.generation);
  internal::Write64<kSequenceOffset>(frame, sequence);
  internal::Write64<kChallengeOffset>(frame, challenge.nonce[0]);
  internal::Write64<kChallengeOffset + 8>(frame, challenge.nonce[1]);
  return frame;
}

constexpr bool Matches(std::span<const uint8_t> bytes, const Frame& expected) {
  if (bytes.size() != expected.size()) return false;
  for (size_t i = 0; i < bytes.size(); ++i) {
    if (bytes[i] != expected[i]) return false;
  }
  return true;
}

constexpr bool ValidHello(const Frame& frame) {
  const Challenge challenge = ExtractChallenge(frame);
  return challenge.Valid() && Matches(frame, Encode(Kind::kHello, challenge, kHandshakeSequence));
}

// Product ACK is canonical: even a matching fixture observation byte is not
// accepted. The caller still has to establish and retain OS peer authority.
constexpr bool MatchesLiveAck(std::span<const uint8_t> bytes,
                              const Challenge& expected, Deadline now,
                              Deadline expires) {
  return now < expires && expected.Valid() &&
         Matches(bytes, Encode(Kind::kAck, expected, kHandshakeSequence));
}

}  // namespace mozc::ipc::fixed_peer_wire

#endif  // MOZC_IPC_FIXED_PEER_FRAME_H_
