// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_SESSION_ZENZ_VERIFY_FIXER_H_
#define MOZC_SESSION_ZENZ_VERIFY_FIXER_H_

#include <cstddef>
#include <cstdint>
#include <map>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "absl/strings/string_view.h"
#include "converter/surface_prefix_constraint.h"
#include "zenz/zenz_token_info.h"
#include "zenz/zenz_wire_protocol.h"

namespace mozc::session {

using zenz::kReviewNumberChars;

// Where Zenz, checking a sentence, first prefers by `threshold` or more a
// token that leaves it.
struct ZenzVerifyDisagreement {
  // Byte offset in the checked sentence.
  size_t offset = 0;
  // Zenz's best token's log probability minus the sentence's own there.
  float margin = 0.0f;
  // The first character of each token Zenz prefers by `threshold` or more
  // to the sentence's, best first, each once.
  std::vector<std::pair<std::string, float>> choices;
};

// Character ranges [first, second) of a sentence that Zenz must not change:
// the user's dictionary words and what Mozc learned from the user.
using ZenzProtectedRanges = std::vector<std::pair<size_t, size_t>>;

// `tokens` is a check of `sentence` (kZenzWireVersionVerify): an entry for
// every token of the sentence, then one for what follows it. Positions where
// Zenz's best token is the end of the text are passed over: the sentence goes
// on there, and so are positions inside `protected_ranges`. Full and half
// width forms count as the same. Returns nullopt when Zenz agrees everywhere,
// or when the tokens do not spell the sentence.
std::optional<ZenzVerifyDisagreement> FindZenzVerifyDisagreement(
    const std::vector<zenz::ZenzTokenInfo>& tokens, absl::string_view sentence,
    float threshold, const ZenzProtectedRanges& protected_ranges = {},
    const ZenzProtectedRanges& collocations = {});

// The sum of the log probabilities of the sentence's tokens and of the end
// after it: how much Zenz likes the whole sentence.
float ZenzVerifyTotal(const std::vector<zenz::ZenzTokenInfo>& tokens);

// Checks Mozc's sentence with Zenz and, where Zenz disagrees, has Mozc
// convert again with the surface fixed up to Zenz's character there; at most
// kMaxFixes times. Holds no converter and no client: the caller does what
// NextStep() asks and reports back, on whatever thread suits it.
//
// Ends (see Stop) when Zenz agrees with the sentence, after kMaxFixes fixes,
// when a fix asks for the same surface prefix again, when Mozc has no path
// with Zenz's characters (the sentence stays as it is), when the fixed
// sentence would replace a word we keep, or when Zenz likes
// the fixed sentence less than the one before (that one is kept).
class ZenzVerifyFixer {
 public:
  static constexpr int kMaxFixes = 3;
  static constexpr size_t kMinReviewChars = 41;
  // Digits Zenz may add to a number it writes in Arabic digits.
  static constexpr int kMaxNumberDigits = 12;

  enum class Stop {
    kNone,
    kPassed,
    kMaxFixes,
    kSameConstraint,
    kNoPath,
    kKeptWord,
    kScoreWorse,
    // A check could not be had: Mozc's sentence stays, even after a fix,
    // since the fixed sentence was not checked.
    kFailed,
    kDirectComparison,
    kLocalComparison,
    // Only the proposed compound was scored. Keep the unscored original.
    kCompoundRejected,
  };

  struct Step {
    enum class Kind {
      kVerify,   // Check `text` against Zenz.
      kConvert,  // Convert again with the surface starting with `text`.
      kDone,
    };
    Kind kind = Kind::kDone;
    std::string text;
  };

  struct ConversionResult {
    // The first candidate's value.
    std::string value;
    // Mozc had a path with the surface prefix and converted along it.
    bool applied = false;
    // The path would replace a protected word with kana or uppercase
    // romaji. Keep the sentence being checked.
    bool kept_word = false;
    // See ZenzProtectedRanges, in `value`.
    ZenzProtectedRanges protected_ranges;
  };

  // `sentence`: Mozc's conversion of the reading. `threshold`: see
  // ZenzConfidenceMarginFor.
  ZenzVerifyFixer(std::string sentence, float threshold,
                  ZenzProtectedRanges protected_ranges = {},
                  bool enable_review = true,
                  ZenzProtectedRanges collocations = {});

  Step NextStep() const;
  // Optional second score for the same prompt. This never consumes a step
  // or changes which sentence must be converted and verified next.
  std::string VerifyAlternative(bool same_readings) const;
  // A local dictionary hint only. It must never be sent for scoring.
  struct WordLookup {
    std::string prefix;
    std::string value;
  };
  std::optional<WordLookup> NextWordLookup(bool same_readings) const;
  struct FocusSentence;
  bool PreferCheckedAlternative();
  bool PreferDistantPair();
  const FocusSentence* DistantPair() const;
  struct LocalComparison {
    size_t segment;
    std::vector<FocusSentence> candidates;
    enum class Policy { kBoth, kCombined };
    Policy policy = Policy::kBoth;
  };
  std::optional<LocalComparison> NearbySpellings() const;
  void StartLocalComparison(LocalComparison comparison);

  // An optional draft for digit verification. Only model-confirmed digits
  // may enter the conversion constraint.
  void DraftDigits(absl::string_view reading);
  bool NeedsDigitDraft() const {
    return phase_ == Phase::kReadDigits && digits_.empty() && !draft_attempted_;
  }
  // Use the same per-proposal dictionary checks in Session and the evaluator.
  SurfacePrefixConstraint SuggestionConstraint(
      bool short_without_context) const;
  // The proposal only changes spelling. Reuse the score for the rest
  // of this sentence without accepting a fix or requesting another score.
  void OnKeptSpelling();
  bool has_kept_spelling() const { return !kept_spellings_.empty(); }
  // Offer a dictionary alternative before the first model request. It
  // must pass the same conversion and rejection checks as any other edit.
  void OfferCompound(std::string value);
  // A later verification requires a direct comparison against the
  // surviving baseline in the same batch. Do not change it until replay.
  bool OfferScoredHomophone(std::vector<std::string> words, uint8_t index,
                            uint8_t lower_mask = 0);
  bool checking_compound() const { return checking_compound_; }
  // A weak proposal can instead move the first kana of a later reading
  // into the preceding segment. Its dictionary path must prove the shift.
  struct BoundaryShift {
    size_t right;
    std::string kana;
  };
  const std::optional<BoundaryShift>& boundary_shift() const {
    return boundary_shift_;
  }
  // The contextual proposals must preserve the reading of a single word.
  bool IsContextualProposal() const {
    return phase_ == Phase::kConvert && choice_ < choices_.size() &&
           (checking_compound_ ||
            (!boundary_shift_ && choices_[choice_].second < threshold_));
  }
  // The answer to a kVerify step: its tokens, or nullopt if it failed.
  // A contextual margin is only valid for the first complete prompt.
  void OnVerified(std::optional<std::vector<zenz::ZenzTokenInfo>> tokens,
                  std::optional<float> initial_margin = std::nullopt);
  // The answer to a kConvert step.
  void OnConverted(const ConversionResult& result);

  // Each segment starts with its current spelling, followed by alternatives
  // with the same reading. Supply these before the corresponding score.
  using Groups = std::vector<std::vector<std::string>>;
  // Keep the source and the edits together. Equal sentences can have
  // different reading boundaries, even within the same check.
  struct FocusSentence {
    float priority = 0;
    std::string text;
    std::vector<std::pair<size_t, std::string>> changed;
    SegmentReplay replay = SegmentReplay::kStandard;
  };
  void SupplyFocus(Groups groups, size_t source = 0,
                   Groups review_groups = {}) {
    focus_groups_ = std::move(groups);
    review_groups_ = std::move(review_groups);
    focus_source_ = source;
  }
  size_t VerifiedSource() const { return verified_source_; }
  size_t FocusSource() const { return focus_source_; }
  SegmentReplay WinnerReplay() const { return focus_winner_.replay; }
  const auto& FocusChanges() const { return focus_winner_.changed; }
  // A missing prompt can also mean that the preceding text was omitted.
  // Standalone requires an empty context and a matching dictionary path.
  enum class FocusContext { kNoPrompt, kWithPrompt, kStandalone };

  // Optional scoring leaves the normal answer untouched until all checks pass.
  void StartFocus(const std::string& baseline, bool retain_initial = false,
                  const std::vector<std::string>& readings = {},
                  FocusContext context = FocusContext::kNoPrompt,
                  const std::vector<std::string>& initial_readings = {},
                  bool prune_rejected = true);
  // Requires exact dictionary replay before the proposed spelling can
  // be submitted for additional scoring. Never changes the kept word.
  bool OfferEarlierCompound();
  void RecordPromptCoverage(absl::string_view debug);
  size_t LinkedSourceChoice() const { return linked_source_choice_; }
  size_t FirstLinkedChoice() const { return first_linked_choice_; }
  // Zero unless the two original runners-up were appended as one choice.
  size_t TwoWordChoice() const { return two_word_choice_; }
  bool ReviewsBeforeCounter() const { return before_counter_; }
  bool ConfirmScoredPair() const {
    return confirm_scored_pair_ && complete_prompts_;
  }
  // A single optional round after ordinary focus. Entry zero is the
  // already checked answer. The scorer can return only a list index.
  std::vector<std::string> StartRerank();
  static std::vector<FocusSentence> InitialAlternatives(
      const Groups& groups, const std::string& initial,
      const std::string& answer);
  // First index requiring both models, or the batch size if none.
  size_t FirstStrictChoice() const { return first_strict_choice_; }
  // Mixed batches can refer to different segmentations. Only prepare a
  // strict substitution if it is the sole challenger, with its own source.
  struct ReplayChoice {
    const FocusSentence& candidate;
    size_t source;
  };
  std::optional<ReplayChoice> StrictReplayChoice() const {
    if (!reranking() || rerank_choices_.size() != 2 ||
        first_strict_choice_ != 1 || first_linked_choice_ || two_word_choice_ ||
        ConfirmScoredPair() || rerank_choices_[1].changed.size() != 1)
      return std::nullopt;
    return ReplayChoice{rerank_choices_[1], rerank_source_};
  }
  const FocusSentence* InitialReplayCandidate() const {
    if (!reranking() || rerank_choices_.size() < 2 ||
        first_strict_choice_ != rerank_choices_.size() ||
        rerank_choices_.back().changed.empty())
      return nullptr;
    return &rerank_choices_.back();
  }
  // A leading word competing after a rejected correction may require
  // a fresh decode of the entire prompt, even on a short sentence.
  const FocusSentence* LeadingReplayCandidate() const {
    const auto* candidate = InitialReplayCandidate();
    if (stop_ != Stop::kScoreWorse || !candidate ||
        candidate->changed.size() != 1 || candidate->changed.front().first != 0)
      return nullptr;
    return candidate;
  }
  bool HasRerankChoices() const { return !rerank_choices_.empty(); }
  bool reranking() const { return rerank_pending_; }
  void FinishRerank(size_t index);
  // Only worker responses count towards the cost of another request.
  size_t FocusScored() const { return focus_scored_; }
  bool HasReusableFocusScore() const;
  bool ReuseFocusScore();
  bool FocusDecided() const;
  void FinishFocus();
  bool focusing() const {
    return focus_index_ < focus_queue_.size() || reviewing() || reranking();
  }
  // Optional extension after ordinary focus finished without a winner.
  // A nonempty reading requests a local score. The empty reading denotes
  // the original prompt, with its original context and configuration.
  bool CanStartContextReview() const {
    return review_input_ && !focusing() && FocusWinner().empty();
  }
  bool reviewing() const { return review_.has_value(); }
  absl::string_view ReviewReading() const;
  absl::string_view ReviewContext() const;
  // Both views of the pending edit, independent of which score is requested
  // first. A final combined sentence has no corresponding single local edit.
  absl::string_view ReviewOriginalText() const;
  absl::string_view ReviewFullText() const;
  struct LocalTexts {
    absl::string_view reading;
    absl::string_view original;
    absl::string_view alternative;
  };
  // The optional preflight only authorizes changing the request order.
  // Every actual request still passes the usual checks in Session.
  using ReviewPermission = bool (*)(absl::string_view original,
                                    absl::string_view full, LocalTexts local);
  void StartContextReview(const std::vector<std::string>& readings,
                          const std::vector<size_t>& fixed_segments = {},
                          ReviewPermission allowed = nullptr);
  LocalTexts ReviewLocalTexts() const;
  enum class ReviewPrune { kNone, kProtected, kFullScore };
  ReviewPrune ReviewPruneReason() const { return review_prune_; }
  bool HasReviewWinner() const { return review_winner_; }
  std::string FocusTarget() const;
  bool FocusTargetUnfolded() const {
    return focus_index_ < focus_queue_.size() &&
           focus_queue_[focus_index_].text == FocusTarget();
  }
  void ScoreFocus(const std::vector<zenz::ZenzTokenInfo>& tokens);
  void AbortFocus();
  const std::string& FocusWinner() const { return focus_winner_.text; }
  void UseFocusWinner() {
    if (focusing() || FocusWinner().empty()) return;
    sentence_ = FocusWinner();
    prefix_ = sentence_;
  }

  bool done() const { return stop_ != Stop::kNone; }
  Stop stop() const { return stop_; }
  // The sentence to show: Mozc's, or Zenz's fix of it.
  const std::string& sentence() const { return sentence_; }
  // The surface prefix the last accepted fix converted with; empty when
  // Mozc's sentence stands.
  const std::string& prefix() const { return prefix_; }
  int verifies() const { return verifies_; }
  int fixes() const { return fixes_; }

 private:
  enum class Phase { kVerifySentence, kReadDigits, kConvert, kDone };

  void TryNextChoice();
  bool CanAnticipateEdit() const;
  void FindNextEdit(std::optional<float> initial_margin = std::nullopt);
  void Finish(Stop stop);

  struct KeptSpelling {
    std::string prefix;
    size_t position;
  };
  std::vector<KeptSpelling> kept_spellings_;

  struct FocusInput {
    std::string text;
    Groups groups;
    ZenzProtectedRanges ranges;
    std::vector<zenz::ZenzTokenInfo> tokens;
    size_t source;
    Groups review_groups;
  };
  void StartDirectComparison(const FocusInput& input, float lead);
  struct Window {
    std::string reading;
    std::string left;
    std::string text;
  };
  struct Alternative {
    size_t segment;
    size_t rank;
    size_t window;
    std::string local;
    std::string full;
    bool first_pass;
    float partial = 0;
    float whole = 0;
    // A cached score alone does not establish that both views of this
    // particular edit passed the current review's privacy checks.
    bool full_checked = false;
    bool evaluated = false;
  };
  struct Review {
    std::string original;  // Full sentence in the scorer's character width.
    std::vector<Window> windows;
    std::vector<Alternative> choices;
    LocalTexts Local(const Alternative& edit) const {
      const auto& window = windows[edit.window];
      return {window.reading, window.text, edit.local};
    }
    // Only the first full requests use this permutation. Keep choices in
    // dictionary order for ranking, local requests and ties.
    std::vector<size_t> full_order;
    size_t next_full = 0;
    // The outstanding score may be for this edit's unchanged local baseline.
    std::optional<size_t> active_choice;
    // Slot zero represents the original prompt. All other slots denote
    // distinct local contexts within this single conversion.
    size_t slot = 0;
    std::string target;
  };
  void AdvanceReview();
  static std::vector<FocusSentence> SeparateRevisions(
      const Groups& first, const Groups& last, const std::string& initial,
      const std::string& answer);
  static std::optional<float> TokenGain(
      const std::vector<zenz::ZenzTokenInfo>& tokens, absl::string_view old,
      absl::string_view next);
  void ConsiderCounter(const FocusInput& input,
                       const std::vector<std::string>& readings);
  void AddLinkedChoices(const FocusInput& first, const FocusInput& last,
                        size_t tail);
  void ConsiderTwoWords(const FocusInput& first, const FocusInput& last,
                        const std::vector<std::string>& readings);
  void ConsiderRetainedWord(const FocusInput& first, const FocusInput& last,
                            const std::vector<std::string>& readings);
  enum class EditScope { kOrdinary, kReviewHead, kStandalonePair };
  void AddCloseAlternatives(const FocusInput& input, EditScope scope,
                            bool allow_hiragana);
  static std::u32string NumberCharacters(std::u32string_view value);
  static bool ProtectedReviewEdit(const Groups& groups, size_t index,
                                  const std::string& word);
  void ApplyFocusScore(float score);
  std::optional<FocusInput> review_input_;
  std::optional<Review> review_;
  bool review_winner_ = false;
  ReviewPrune review_prune_ = ReviewPrune::kNone;
  // Full and local scores belong only to this check. Short inputs never
  // opt into the cache or retain the baseline token list after StartFocus.
  std::optional<std::map<std::pair<size_t, std::string>, float>> scores_;
  size_t verified_source_ = 0;
  size_t focus_source_ = 0;
  Groups focus_groups_;
  Groups review_groups_;
  std::vector<FocusInput> focus_inputs_;
  // Only for this verification. A failed revision cannot beat the
  // baseline on a second comparison with the same full prompt.
  std::string inferior_target_;
  bool strictly_inferior_ = false;
  bool before_counter_ = false;
  std::vector<FocusSentence> focus_queue_;
  float focus_initial_ = 0;
  float focus_runner_up_ = 0;
  size_t focus_index_ = 0;
  size_t focus_scored_ = 0;
  float focus_best_ = 0;
  FocusSentence focus_winner_;
  bool focus_started_ = false;
  std::vector<FocusSentence> rerank_choices_;
  size_t rerank_source_ = 0;
  size_t first_strict_choice_ = 1;
  size_t linked_source_choice_ =
      0;  // The single edit shared by every joint path.
  size_t first_linked_choice_ = 0;  // Zero unless a joint path was appended.
  size_t two_word_choice_ = 0;
  bool rerank_pending_ = false;
  bool confirm_scored_pair_ = false;
  bool complete_prompts_ = true;
  // kScoreWorse drops the losing score instead of saving a focus input.
  bool complete_rollback_score_ = false;
  std::string original_;
  float threshold_;
  std::string sentence_;
  std::string prefix_;
  Phase phase_ = Phase::kVerifySentence;
  Stop stop_ = Stop::kNone;
  bool checking_compound_ = false;
  std::optional<BoundaryShift> boundary_shift_;
  int verifies_ = 0;
  int fixes_ = 0;

  // The sentence before the last fix and Zenz's total for it.
  std::optional<std::pair<std::string, float>> previous_;
  std::string previous_prefix_;
  ZenzProtectedRanges initial_collocations_;
  ZenzProtectedRanges protected_;
  ZenzProtectedRanges previous_protected_;
  std::set<std::string> seen_prefixes_;

  // The disagreement being fixed.
  std::string head_;  // The sentence before it.
  std::vector<std::pair<std::string, float>> choices_;
  size_t choice_ = 0;
  // A number in Arabic digits read so far; the text checked for its next
  // digit.
  std::string digits_;
  std::string digit_draft_;
  bool draft_attempted_ = false;
  std::string pending_text_;
  // The choices whose number has been read on.
  std::set<size_t> reading_digits_done_;
};

}  // namespace mozc::session

#endif  // MOZC_SESSION_ZENZ_VERIFY_FIXER_H_
