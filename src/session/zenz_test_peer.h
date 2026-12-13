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
};

}  // namespace mozc::session

#endif  // MOZC_SESSION_ZENZ_TEST_PEER_H_
