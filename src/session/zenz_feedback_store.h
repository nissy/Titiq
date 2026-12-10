#ifndef MOZC_SESSION_ZENZ_FEEDBACK_STORE_H_
#define MOZC_SESSION_ZENZ_FEEDBACK_STORE_H_

#include <string>
#include <vector>

#include "absl/strings/string_view.h"

namespace mozc {
namespace session {

// What was recorded for one key/context_class/value.
struct ZenzFeedbackDecision {
  int accepted_count = 0;
  // Every rejected record, including a manual block.
  int rejected_count = 0;
  bool hard_rejected = false;
};

struct ZenzFeedbackCandidate {
  std::string value;
  int accepted_count = 0;
  int rejected_count = 0;
};

// What the user did with the continuations Zenz offered after a commit (see
// zenz_continuation_predictor.h): key = the committed text, value = the
// offered continuation, context_class = "continuation".
//
// The records are appended as v2 UTF-8 TSV rows to zenz_feedback.tsv in the
// Mozc user profile directory:
//   v2  accepted|rejected  key  context_class  value  reason
// Lookups match key, context_class and value exactly; context classes are
// never merged.  The file may still hold rows that Zenz live correction
// wrote in earlier versions (other context classes, "accepted_rollback"
// rows, unversioned v1 rows).  They never match a "continuation" lookup: v2
// rows of other classes are read and left alone, the rest are skipped.
//
// Incognito/privacy must be checked by the caller before consulting or
// writing this persistent store.
class ZenzFeedbackStore {
 public:
  ZenzFeedbackDecision Decide(absl::string_view key,
                              absl::string_view context_class,
                              absl::string_view value) const;

  // Whether the value was blocked by RecordManualBlock().
  bool IsManuallyBlocked(absl::string_view key,
                         absl::string_view context_class,
                         absl::string_view value) const;

  // Values accepted at least once for key/context_class, except blocked ones
  // and ones rejected more often than accepted.  The best supported comes
  // first.
  std::vector<ZenzFeedbackCandidate> GetAcceptedCandidates(
      absl::string_view key,
      absl::string_view context_class) const;

  // Returns true only when the record was validated and flushed.
  bool RecordAccepted(absl::string_view key,
                      absl::string_view context_class,
                      absl::string_view value);

  // A rejection that only lowers the value's rank; |reason| is stored as is.
  void RecordRejected(absl::string_view key,
                      absl::string_view context_class,
                      absl::string_view value,
                      absl::string_view reason);

  // A block that holds whatever was accepted.  Idempotent; the caller must be
  // able to observe persistence failure.
  [[nodiscard]] bool RecordManualBlock(absl::string_view key,
                                       absl::string_view context_class,
                                       absl::string_view value);

  // Removes every record: the file is learning, cleared with the rest of it.
  static void Clear();
};

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_ZENZ_FEEDBACK_STORE_H_
