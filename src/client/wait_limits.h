// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_CLIENT_WAIT_LIMITS_H_
#define MOZC_CLIENT_WAIT_LIMITS_H_

#include "absl/time/time.h"

// How long input waits for a converter that stopped or does not answer. Only
// a client that is told what it may wait for uses these (#478).
namespace mozc::client {

// An application that asks an input method about a key acts on the key itself
// after this long. Measured in TextEdit and Chrome on macOS 27.2.1; Safari
// goes on waiting. Whatever an event does ends well before it.
inline constexpr absl::Duration kApplicationWait = absl::Seconds(3);
// What a key may take that needs the converter, and the end of an edit. In
// Office, where nothing is held, a letter could have two seconds if Word is
// measured to wait as long as the others.
inline constexpr absl::Duration kKeyWait = absl::Seconds(1);
// The same for what goes on without the converter.
inline constexpr absl::Duration kBriefWait = absl::Milliseconds(200);
// For an event and all that comes in the middle of it.
inline constexpr absl::Duration kEventWait = absl::Milliseconds(1500);
// When the first write of an event may still begin: with a mark, which is
// first read once more, and without one.
inline constexpr absl::Duration kMarkedWriteStart = absl::Seconds(2);
inline constexpr absl::Duration kWriteStart = absl::Milliseconds(2500);
// For how long a start, or a converter that does not answer, is waited for
// without stopping anyone.
inline constexpr absl::Duration kStartWait = absl::Seconds(30);
// How often held letters are tried.
inline constexpr absl::Duration kHoldInterval = absl::Milliseconds(250);
// Where a field answers no text for a mark, how long after the last key it is
// still replaced without another one.
inline constexpr absl::Duration kUnreadHold = absl::Seconds(3);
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

static_assert(kGlance < kLookWait && kLookWait <= kBriefWait &&
              kLookWait < kLookInterval);
static_assert(kBriefWait < kKeyWait && kKeyWait <= kEventWait && kEventWait < kMarkedWriteStart &&
              kMarkedWriteStart < kWriteStart &&
              kWriteStart < kApplicationWait);
// One start must neither pass for a steady run nor outlast the pause.
static_assert(kApplicationWait < kStartWait && kStartWait <= kSteadyRun &&
              kStartWait <= kRetryInterval &&
              kRetryInterval < kLongRetryInterval);

}  // namespace mozc::client

#endif  // MOZC_CLIENT_WAIT_LIMITS_H_
