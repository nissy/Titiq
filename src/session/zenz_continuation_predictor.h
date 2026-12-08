// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_SESSION_ZENZ_CONTINUATION_PREDICTOR_H_
#define MOZC_SESSION_ZENZ_CONTINUATION_PREDICTOR_H_

#include <cstdint>
#include <memory>
#include <string>

#include "absl/strings/string_view.h"
#include "session/zenz_feedback_store.h"
#include "session/zenz_live_corrector.h"

namespace mozc {
namespace session {

// What is offered of the text Zenz wrote after the user's: its first
// sentence when it ends there, or nothing (a fragment that stops midway, a
// lone punctuation mark, an emoji, something that goes on and on).
std::string TrimZenzContinuation(absl::string_view generated);

// What is offered after |text| was committed, given what Zenz predicted (may
// be empty) and what the user did with earlier offers after the same text.
// A continuation the user took before comes first, whether or not Zenz
// answered in time; one the user declined twice is not offered again. |personal|
// is false where nothing the user did may be read (incognito).
std::string ChooseZenzContinuation(const ZenzFeedbackStore& store, absl::string_view text,
                                   absl::string_view predicted, bool personal);

// Remembers that the user took (|accepted|) or declined the continuation
// offered after |text|. Both are the user's own word, not a statistic:
// taking it once is enough, and declining it twice (once may be a slip).
void RecordZenzContinuationFeedback(ZenzFeedbackStore* store, absl::string_view text,
                                    absl::string_view continuation, bool accepted);

// Asks Zenz how the text being composed goes on, so that the answer is there
// when the text is committed. Nothing waits for it: an answer that has not
// arrived by then is dropped.
class ZenzContinuationPredictor {
 public:
  explicit ZenzContinuationPredictor(std::unique_ptr<ZenzClient> client);

  // Asks, in the background, how |text| goes on. |left_context| is what the
  // document holds before it. Asking for the same text again does nothing;
  // another text replaces the request.
  void Request(absl::string_view left_context, absl::string_view text,
               absl::string_view pipe_name, uint32_t timeout_msec);

  // The continuation of |text| if it was asked for and the answer is there,
  // otherwise nothing. Either way the request is over.
  std::string Take(absl::string_view text);

  // Whether |text| is what was last asked about: it passed every check for
  // offering a continuation, answered or not.
  bool IsAskedAbout(absl::string_view text) const { return !text_.empty() && text == text_; }

  void Cancel();

 private:
  ZenzLiveCorrector worker_;
  std::string text_;
  uint32_t generation_ = 0;
};

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_ZENZ_CONTINUATION_PREDICTOR_H_
