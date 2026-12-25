// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#ifndef MOZC_SESSION_ZENZ_VERIFY_FIXER_H_
#define MOZC_SESSION_ZENZ_VERIFY_FIXER_H_

#include <cstddef>
#include <optional>
#include <set>
#include <string>
#include <utility>
#include <vector>

#include "absl/strings/string_view.h"
#include "converter/surface_prefix_constraint.h"
#include "zenz/zenz_token_info.h"

namespace mozc::session {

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
    float threshold, const ZenzProtectedRanges& protected_ranges = {});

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
                  ZenzProtectedRanges protected_ranges = {});

  Step NextStep() const;
  // Use the same per-proposal dictionary checks in Session and the evaluator.
  SurfacePrefixConstraint SuggestionConstraint(
      bool short_without_context) const;
  // The proposal only changes spelling. Reuse the score for the rest
  // of this sentence without accepting a fix or requesting another score.
  void OnKeptSpelling();
  bool has_kept_spelling() const { return !kept_spellings_.empty(); }
  // The answer to a kVerify step: its tokens, or nullopt if it failed.
  void OnVerified(std::optional<std::vector<zenz::ZenzTokenInfo>> tokens);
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
  };
  void SupplyFocus(const Groups& groups, size_t source = 0) {
    focus_groups_ = groups;
    focus_source_ = source;
  }
  size_t FocusSource() const { return focus_source_; }
  const auto& FocusChanges() const { return focus_winner_.changed; }
  // Optional scoring leaves the normal answer untouched until all checks pass.
  void StartFocus(const std::string& baseline);
  size_t FocusScored() const { return focus_index_; }
  bool FocusDecided() const;
  void FinishFocus() { focus_queue_.resize(focus_index_); }
  bool focusing() const { return focus_index_ < focus_queue_.size(); }
  std::string FocusTarget() const;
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
  void FindNextEdit();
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
  };
  size_t focus_source_ = 0;
  Groups focus_groups_;
  std::vector<FocusInput> focus_inputs_;
  std::vector<FocusSentence> focus_queue_;
  float focus_initial_ = 0;
  float focus_runner_up_ = 0;
  size_t focus_index_ = 0;
  float focus_best_ = 0;
  FocusSentence focus_winner_;
  bool focus_started_ = false;
  std::string original_;
  float threshold_;
  std::string sentence_;
  std::string prefix_;
  Phase phase_ = Phase::kVerifySentence;
  Stop stop_ = Stop::kNone;
  int verifies_ = 0;
  int fixes_ = 0;

  // The sentence before the last fix and Zenz's total for it.
  std::optional<std::pair<std::string, float>> previous_;
  std::string previous_prefix_;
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
  std::string pending_text_;
  // The choices whose number has been read on.
  std::set<size_t> reading_digits_done_;
};

}  // namespace mozc::session

#endif  // MOZC_SESSION_ZENZ_VERIFY_FIXER_H_
