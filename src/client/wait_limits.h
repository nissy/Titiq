// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_CLIENT_WAIT_LIMITS_H_
#define MOZC_CLIENT_WAIT_LIMITS_H_

#include "absl/time/time.h"

// How long input waits for a converter that stopped or does not answer. Only
// a client that is told what it may wait for uses these (#478).
namespace mozc::client {

// What a key may take that needs the converter, from its start to its answer.
// As long as every client waits for an answer (kDefaultTimeout in client.cc):
// one that was stopped for 25 seconds still converts what was typed.
inline constexpr absl::Duration kKeyWait = absl::Seconds(30);
// The same for what goes on without the converter, and for a start that is
// tried again after a failure. The first answer of a converter that the system
// reads from the disk again took up to 2.2 seconds.
inline constexpr absl::Duration kBriefWait = absl::Seconds(3);
// To see whether a converter that did not answer does again.
inline constexpr absl::Duration kLookWait = absl::Milliseconds(200);
// A look without a wait: one that is ready answers well within this.
inline constexpr absl::Duration kGlance = absl::Milliseconds(30);
// How often to look at a converter that failed, and at protection.
inline constexpr absl::Duration kLookInterval = absl::Seconds(1);
// A converter that ran this long did not fail to start.
inline constexpr absl::Duration kSteadyRun = absl::Seconds(30);
inline constexpr absl::Duration kRetryInterval = absl::Seconds(30);
inline constexpr absl::Duration kLongRetryInterval = absl::Minutes(5);
inline constexpr int kFailuresBeforeLongInterval = 5;

// A look is short beside the wait that it replaces, and at one look in each
// interval most of the time stays free.
static_assert(kGlance < kLookWait && kLookWait < kBriefWait &&
              kBriefWait < kKeyWait && kLookWait < kLookInterval);
// One key alone must neither pass for a steady run nor outlast the pause.
static_assert(kKeyWait <= kSteadyRun && kKeyWait <= kRetryInterval &&
              kRetryInterval < kLongRetryInterval);

}  // namespace mozc::client

#endif  // MOZC_CLIENT_WAIT_LIMITS_H_
