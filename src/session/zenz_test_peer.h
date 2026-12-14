// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_SESSION_ZENZ_TEST_PEER_H_
#define MOZC_SESSION_ZENZ_TEST_PEER_H_

#include <memory>
#include <utility>

#include "session/session.h"
#include "session/zenz_live_corrector.h"

namespace mozc::session {

class SessionTestPeer {
 public:
  // Exercise the real timer and fallback without contacting a local scorer.
  static void SetScorer(Session& session, std::unique_ptr<ZenzClient> client) {
    session.zenz_live_corrector_ =
        std::make_unique<ZenzLiveCorrector>(std::move(client));
  }

  static void SetPendingZenzChoice(Session& session, std::string value,
                                   engine::ZenzPlacedChange change,
                                   bool withheld) {
    Session::ZenzRejectionCandidate choice{std::move(value),
                                           {std::move(change)}};
    if (withheld) {
      session.zenz_rejection_withheld_.push_back(std::move(choice));
    } else {
      session.zenz_rejection_reverted_ = std::move(choice);
    }
  }

  static bool AcceptsZenzChange(const Session& session,
                                const engine::ZenzChange& change) {
    Session::PendingZenzLiveCorrection pending;
    pending.sentence_segments.push_back(
        {change.mozc,
         {{change.reading, change.mozc, change.reading, change.mozc}}});
    engine::ConversionForCheck correction;
    correction.value = change.zenz;
    correction.segments.push_back({change.reading, change.zenz, change.reading,
                                   change.zenz, change.reading});
    return session.TakeZenzFixUnlessTurnedDown(change.mozc, correction,
                                               &pending);
  }
};

}  // namespace mozc::session

#endif  // MOZC_SESSION_ZENZ_TEST_PEER_H_
