// Copyright 2010-2021, Google Inc.
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//     * Redistributions of source code must retain the above copyright
// notice, this list of conditions and the following disclaimer.
//     * Redistributions in binary form must reproduce the above
// copyright notice, this list of conditions and the following disclaimer
// in the documentation and/or other materials provided with the
// distribution.
//     * Neither the name of Google Inc. nor the names of its
// contributors may be used to endorse or promote products derived from
// this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

// A class handling the converter on the session layer.

#ifndef MOZC_ENGINE_SESSION_CONVERTER_INTERFACE_H_
#define MOZC_ENGINE_SESSION_CONVERTER_INTERFACE_H_

#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "absl/functional/function_ref.h"
#include "absl/strings/string_view.h"
#include "absl/time/time.h"
#include "absl/types/span.h"
#include "base/conversion_revision.h"
#include "composer/composer.h"
#include "converter/attribute.h"
#include "converter/converter_interface.h"
#include "converter/reading_search.h"
#include "converter/segments.h"
#include "engine/retry_segment.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "transliteration/transliteration.h"

namespace mozc {
namespace engine {

// What EngineConverterInterface::ConvertForCheck() gives.
struct ConversionForCheck {
  // The first candidates of the conversion segments.
  std::string value;
  // Character ranges [first, second) of `value` that come from the user:
  // user dictionary words, learned or pinned candidates, and explicit
  // choices in the current live composition.
  std::vector<std::pair<size_t, size_t>> user_ranges;
  // The system dictionary's proper nouns in the first candidates, with their
  // offsets (bytes) in the reading and in `value`.
  std::vector<converter::ProperNounSpan> proper_nouns;
  // Each conversion segment's reading and first candidate, and of them the
  // content word's.
  struct Segment {
    std::string key;
    std::string value;
    std::string content_key;
    std::string content_value;
    // The first candidate's reading: where Mozc fixed a typing or spelling
    // mistake, the fixed reading (ふんいき for a typed ふいんき).
    std::string reading;

    // Byte offsets in the check use the same reading even if the candidate
    // supplies no key. Keep the raw reading for strict replay comparisons.
    absl::string_view ReadingForCheck() const {
      return reading.empty() ? key : reading;
    }
  };
  std::vector<Segment> segments;
  // The top spelling and eligible alternatives with the same reading.
  std::vector<std::vector<std::string>> focus_groups;
  // Original candidates for unchanged positions in a rescored sentence.
  std::vector<converter::Candidate> checked_heads;
  // Distinct spellings in list order. An ineligible rank stays empty.
  std::vector<std::vector<std::string>> review_groups;
  // Only extraction can certify the original candidate. Its reading alone
  // does not distinguish a typing correction from an ordinary word.
  bool plain_single_word = false;
  // An alternative, never the default. Requires a full check before use.
  std::string preceding_compound;
  // Recheck the winner on its own path without collecting a second list.
  bool plain_homophone = false;
  std::vector<std::string> homophones;
};

// Only the accepted plan survives the check for live-to-Space replay.
struct CheckedSegmentPlan {
  std::vector<converter::Candidate> original;
  // Index and exact spelling selected from the same-reading group.
  std::vector<std::pair<size_t, std::string>> changed;
  // Context review must reproduce the approved paths even if a different
  // segmentation would produce exactly the same text.
  bool require_exact_replay = false;
  // From before the first checked conversion, not when the plan was chosen.
  DictionarySnapshot dictionary;
  // Ordinary focus may discard a temporary name on a different spelling.
  // Require an exact replay of the selected non-name and its typed reading.
  bool restore_focus_source = false;
  SegmentReplay replay = SegmentReplay::kStandard;
  // A Space conversion still has to publish the result before the review
  // expires. Later conversion of an already visible live fix is not timed.
  absl::Time publish_before = absl::InfiniteFuture();
  // A homophone can be verified without a focus candidate list. Keep only
  // the approved reading and spelling, never a candidate to reinsert.
  struct Homophone {
    std::string key;
    std::string value;
    // A later key ages conversion history. Recheck a displayed live word
    // under a fresh, stable revision while retaining the dictionary stamp.
    std::optional<uint64_t> initial_revision;
  };
  std::optional<Homophone> homophone = std::nullopt;
  bool ChecksPublication() const {
    return homophone.has_value() || replay == SegmentReplay::kBoundaryShift;
  }

  // ReadsAsAnother alone misses spelling corrections and partial metadata.
  static bool IsBoundaryWord(const converter::Candidate& head) {
    using converter::Attribute;
    return head.reading_correction ==
               converter::Candidate::ReadingCorrection::kNone &&
           head.corrected_reading.empty() && !head.typing_correction_origin &&
           !head.typing_correction_scope && !head.segment_history_match &&
           !head.collocation_id && head.user_dictionary_spans.empty() &&
           head.proper_noun_spans.empty() &&
           !(head.attributes &
             (Attribute::SPELLING_CORRECTION | Attribute::TYPING_CORRECTION |
              Attribute::TYPING_COMPLETION | Attribute::POST_CORRECTION |
              Attribute::COMMAND_CANDIDATE));
  }

  // Index refers to the constrained replay, not the original conversion.
  bool MatchesJoinedPath(size_t index, absl::string_view key,
                         absl::string_view value) const {
    if (replay != SegmentReplay::kJoinLastEdits || !require_exact_replay ||
        restore_focus_source || changed.size() != 3 || original.size() < 4 ||
        index >= original.size() - 1 || key.empty() || value.empty())
      return false;
    for (const auto& [i, word] : changed) {
      if (i >= original.size() || word.empty() || original[i].key.empty() ||
          original[i].value.empty() || original[i].value == word)
        return false;
    }
    const size_t head = changed[0].first;
    const size_t stem = changed[1].first;
    const size_t tail = changed[2].first;
    if (head + 1 >= stem || stem + 1 != tail) return false;
    if (index == stem)
      return key == original[stem].key + original[tail].key &&
             value == changed[1].second + changed[2].second;
    const auto& source = original[index > stem ? index + 1 : index];
    return key == source.key &&
           value == (index == head ? changed[0].second : source.value);
  }
};

struct ConversionPreferences {
  bool use_history;

  // This is a flag to check if the converter should return the suggestion
  // or not. Indeed, the design is actually twisted, because clients should
  // be able to avoid the invocation of EngineConverter::Suggest, if they'd
  // like. However, The current EngineConverter's architecture is too
  // complicated and has too many limitations to ensure the full state
  // transition. In order to support "skipping suggestion" for the performance
  // without current client's breakage in short period, this flag is
  // introduced.
  // TODO(hidehiko,komatsu): Remove this flag, when the full EngineConverter
  //   refactoring is done and gets safer for future development/extensions.
  bool request_suggestion;

  // Keep a postal-code numeric literal TOP1 during live conversion, as well
  // as explicit conversion in live mode; leave the ZIP dictionary enabled.
  bool prefer_zipcode_literal_top = false;

  // Live conversion must not select an exact CANDIDATE_ONLY English spelling.
  // Ordinary explicit conversion and suggestion do not set this option.
  bool prevent_candidate_only_english_auto_selection = false;
  std::shared_ptr<const CheckedSegmentPlan> checked_plan;
  // Only the current key may request an inline decision. Never infer this
  // from client_context(), which may still describe the first keystroke.
  bool rank_immediate_live = false;
};

// Class handling ConverterInterface with a session state.  This class
// support stateful operations related with the converter.
class EngineConverterInterface {
 public:
  virtual ~EngineConverterInterface() = default;

  typedef int States;
  enum State {
    NO_STATE = 0,
    COMPOSITION = 1,
    SUGGESTION = 2,
    PREDICTION = 4,
    CONVERSION = 8,
  };

  // Check if the current state is in the state bitmap.
  virtual bool CheckState(States) const = 0;

  // Indicate if the conversion session is active or not.  In general,
  // Convert functions make it active and Cancel, Reset and Commit
  // functions make it deactive.
  virtual bool IsActive() const = 0;

  // Return the default conversion preferences to be used for custom
  // conversion.
  virtual const ConversionPreferences& conversion_preferences() const = 0;

  // Sends a conversion request to the converter.
  virtual bool Convert(const composer::Composer& composer,
                       const commands::Context& context,
                       const ConversionPreferences& preferences) = 0;
  virtual bool Convert(const composer::Composer& composer,
                       const commands::Context& context) {
    return Convert(composer, context, conversion_preferences());
  }

  // Ordinary live conversion only. Optional result from the ranked segments
  // before presentation changes the candidate list. Implementations without
  // this capability leave the caller on the ordinary ConvertForCheck path.
  virtual bool ConvertAndCaptureForCheck(
      const composer::Composer& composer, const commands::Context& context,
      const ConversionPreferences& preferences,
      std::optional<ConversionForCheck>* shown) {
    shown->reset();
    return Convert(composer, context, preferences);
  }

  // Convert() with the surface starting with `constraint.prefix` (Zenz's
  // fix), where Mozc has such a path and it stays first after the ranking;
  // otherwise Convert(). `outcome` (may be null) is kApplied when the prefix
  // was kept. Automatic choices made by the prefix are not learned on commit.
  virtual bool ConvertWithSurfacePrefix(
      const composer::Composer& composer, const commands::Context& context,
      const ConversionPreferences& preferences,
      const SurfacePrefixConstraint& constraint,
      SurfacePrefixOutcome* outcome) {
    if (outcome != nullptr) {
      *outcome = SurfacePrefixOutcome::kUnsupported;
    }
    return Convert(composer, context, preferences);
  }

  // The first candidates of what Convert() would show now, without changing
  // this converter, the converter's learning or the rewriters' state. With
  // `constraint`, the surface starts with its prefix where Mozc has such a
  // path (`outcome` says whether). Used by Zenz's check of the conversion.
  // Returns nullopt where Convert() would fail.
  virtual std::optional<ConversionForCheck> ConvertForCheck(
      const composer::Composer& composer, const commands::Context& context,
      const ConversionPreferences& preferences,
      const SurfacePrefixConstraint* constraint,
      SurfacePrefixOutcome* outcome) const {
    return std::nullopt;
  }

  // Get reading text (e.g. from "猫" to "ねこ").
  virtual bool GetReadingText(absl::string_view str, std::string* reading) = 0;

  // Send a transliteration request to the converter.
  virtual bool ConvertToTransliteration(
      const composer::Composer& composer, const commands::Context& context,
      transliteration::TransliterationType type) = 0;

  // Convert the current composition to half-width characters.
  // NOTE(komatsu): This function might be merged to ConvertToTransliteration.
  virtual bool ConvertToHalfWidth(const composer::Composer& composer,
                                  const commands::Context& context) = 0;

  // Switch the composition to Hiragana, full-width Katakana or
  // half-width Katakana by rotation.
  virtual bool SwitchKanaType(const composer::Composer& composer,
                              const commands::Context& context) = 0;

  // Sends a suggestion request to the converter.
  virtual bool Suggest(const composer::Composer& composer,
                       const commands::Context& context,
                       const ConversionPreferences& preferences) = 0;
  virtual bool Suggest(const composer::Composer& composer,
                       const commands::Context& context) {
    return Suggest(composer, context, conversion_preferences());
  }

  // Sends a prediction request to the converter.
  virtual bool Predict(const composer::Composer& composer,
                       const commands::Context& context,
                       const ConversionPreferences& preferences) = 0;
  virtual bool Predict(const composer::Composer& composer,
                       const commands::Context& context) {
    return Predict(composer, context, conversion_preferences());
  }

  // Clear conversion segments, but keep the context.
  virtual void Cancel() = 0;

  // A selected command must be executed on commit before typing continues.
  virtual bool CanResumeLiveEditing() const { return CheckState(CONVERSION); }

  // Rebuild the same live composition after an edit. Keep the user's
  // segment boundaries and any candidates they explicitly chose.
  virtual void CancelForLiveEditing() { Cancel(); }
  virtual bool HasLiveChoices() const { return false; }
  virtual bool HasLiveEdits() const { return HasLiveChoices(); }

  // Clear conversion segments and the context.
  virtual void Reset() = 0;

  // A rejected conversion has no text, learning, or boundary changes.
  // Command candidates can succeed intentionally without committing text.
  enum class ConversionCommit { kRejected, kCommand, kCommitted };
  virtual ConversionCommit Commit(const composer::Composer& composer,
                                  const commands::Context& context) = 0;

  // Commit the current context and update the converter's state.
  // Used for synchronizing context updates with the converter whenever the user
  // performs an edit (e.g., via Backspace).
  virtual void CommitContext(const composer::Composer& composer,
                             const commands::Context& context) = 0;

  // Choosing a row does not prove it committed. Only kCommitted returns a
  // consumed reading and a text result, as does kSubmittedPrefix when the
  // lower converter submits a prefix without running FinishConversion.
  // A command can succeed without text; a failed lookup or commit cannot.
  enum class SuggestionCommit {
    kUnknownId,
    kRejected,
    kCommand,
    kSubmittedPrefix,
    kCommitted,
  };
  virtual SuggestionCommit CommitSuggestionByIndex(
      size_t index, const composer::Composer& composer,
      const commands::Context& context, size_t* committed_key_size) = 0;

  // A focused prediction can still consume only a prefix. Submit that
  // selection by this exact ID so the composer retains the remaining text.
  virtual std::optional<int> SelectedPartialPredictionId() const {
    return std::nullopt;
  }

  virtual SuggestionCommit CommitSuggestionById(
      int id, const composer::Composer& composer,
      const commands::Context& context, size_t* committed_key_size) = 0;

  // Fix only the conversion of the first segment, and keep the rest.
  // The caller should delete characters from composer based on returned
  // |committed_key_size|.
  virtual ConversionCommit CommitFirstSegment(const composer::Composer& composer,
                                              const commands::Context& context,
                                              size_t* committed_key_size) = 0;

  // Fix only the [0, focused] conversion segments, and keep the rest.
  // The caller should delete characters from composer based on returned
  // |committed_key_size|.
  virtual ConversionCommit CommitHeadToFocusedSegments(
      const composer::Composer& composer, const commands::Context& context,
      size_t* committed_key_size) = 0;

  // Commit the preedit string represented by Composer.
  virtual void CommitPreedit(const composer::Composer& composer,
                             const commands::Context& context) = 0;

  // Commit the preedit string represented by Composer.
  // If |mark_preedit_as_reranked| is true, the committed raw preedit is
  // treated like an explicitly selected non-default candidate for user segment
  // history.  The default implementation preserves compatibility with
  // EngineConverterInterface implementations that do not need the extra signal.
  virtual void CommitPreedit(const composer::Composer& composer,
                             const commands::Context& context,
                             bool mark_preedit_as_reranked) {
    (void)mark_preedit_as_reranked;
    CommitPreedit(composer, context);
  }

  // Commit the preedit string represented by Composer, optionally preserving
  // conversion-time segment boundaries for user segment history.  The default
  // implementation ignores |segment_keys| to preserve compatibility with
  // lightweight implementations.
  virtual void CommitPreedit(const composer::Composer& composer,
                             const commands::Context& context,
                             bool mark_preedit_as_reranked,
                             const std::vector<std::string>& segment_keys) {
    (void)segment_keys;
    CommitPreedit(composer, context, mark_preedit_as_reranked);
  }

  // Returns the key boundaries of the currently visible conversion segments.
  // This is used only to preserve the user's explicit hiragana choice after
  // ConvertCancel.  Lightweight implementations can ignore it.
  virtual bool GetConversionSegmentKeys(
      std::vector<std::string>* segment_keys) const {
    if (segment_keys != nullptr) {
      segment_keys->clear();
    }
    return false;
  }

  // The selected candidate of each conversion segment, as
  // ConversionForCheck's segments have the first: what a commit would commit.
  // False when there is no conversion.
  virtual bool GetSelectedSegments(
      std::vector<ConversionForCheck::Segment>* segments) const {
    if (segments != nullptr) {
      segments->clear();
    }
    return false;
  }

  // The conversion for the retry key: each segment with the other words of
  // the same reading. Empty when there is no conversion.
  virtual std::vector<RetrySegment> GetRetrySegments() const { return {}; }

  // The readings the keys may have been meant for, instead of the one of the
  // conversion on screen. Null without a conversion. Words the user chose or
  // registered, and segments with a length the user set, are left alone.
  virtual std::unique_ptr<converter::ReadingSearch> SearchReadings(
      const composer::Composer& composer,
      const commands::Context& context) const {
    return nullptr;
  }
  // The conversion on screen with one other particle, the likeliest first.
  // `goes_on` is asked before each conversion: once it is false, there are
  // none.
  virtual std::vector<converter::ParticleChange> FindParticleChanges(
      const composer::Composer& composer, const commands::Context& context,
      absl::FunctionRef<bool()> goes_on) const {
    return {};
  }

  // Convert(), with the words chosen and the segments resized in the
  // conversion there is now, with live conversion or without. The words the
  // retry key put there stay only with `keep_retried`.
  virtual bool ConvertKeepingEdits(const composer::Composer& composer,
                                   const commands::Context& context,
                                   const ConversionPreferences& preferences,
                                   bool keep_retried) {
    return false;
  }

  // Resume navigation on the displayed word covering the previous focus.
  // The offset is in bytes of the original reading, not the surface text.
  virtual void RestoreRetryFocus(size_t reading_offset) {}

  // Replaces the words, closes the list and focuses the first of them. They
  // count as chosen by the user, except that GetRetrySegments() does not
  // give them as fixed. False when a word is not there: the conversion is
  // then to be thrown away (callers work on a Clone()).
  virtual bool ReplaceForRetry(absl::Span<const RetryReplacement> changes) {
    return false;
  }

  // Shows the text of another reading. False, with nothing to be relied on,
  // where that very text cannot be shown.
  virtual bool ReplaceReadingForRetry(const RetryReadingChange& change) {
    return false;
  }
  // Whether the last word shown is one put there by ReplaceReadingForRetry().
  virtual bool ShowsRetriedReadingAtEnd() const { return false; }
  // Shows the reading as typed where a corrected one is shown. False when
  // there is none.
  virtual bool RestoreTypedReadings() { return false; }

  // The reading of the prediction chosen now (おはよう for おはよう picked
  // after おは); empty when no prediction is chosen.
  virtual std::string GetSelectedPredictionKey() const { return ""; }

  // Check the exact visible regular candidate before persisting a pin. IDs
  // are ephemeral and may also refer to meta or command candidates.
  virtual bool CanPinCandidate(int candidate_id, absl::string_view reading,
                               absl::string_view value) const {
    (void)candidate_id;
    (void)reading;
    (void)value;
    return false;
  }

  // Reorder the verified candidate without re-running conversion or Zenz.
  // Lightweight engines may keep the default no-op behavior.
  virtual bool PromotePinnedCandidate(int candidate_id,
                                      absl::string_view reading,
                                      absl::string_view value) {
    (void)candidate_id;
    (void)reading;
    (void)value;
    return false;
  }

  // Retrieves proper-noun lexical spans of the currently selected normal
  // Mozc conversion, with absolute UTF-8 byte offsets in the full reading
  // and selected surface.  False means no trustworthy snapshot is available.
  virtual bool GetSelectedProperNounSpans(
      std::vector<converter::ProperNounSpan>* spans) const {
    if (spans != nullptr) {
      spans->clear();
    }
    return false;
  }

  // Returns positive user-dictionary path evidence for selected conversion
  // candidates. Offsets refer to the complete selected key and value.
  // False means no verified spans; it does not prove absence of user entries.
  virtual bool GetSelectedUserDictionarySpans(
      std::vector<converter::UserDictionarySpan>* spans) const {
    if (spans != nullptr) {
      spans->clear();
    }
    return false;
  }

  // Commit prefix of the preedit string represented by Composer.
  // The caller should delete characters from composer based on returned
  // |committed_size|.
  virtual void CommitHead(size_t count, const composer::Composer& composer,
                          size_t* committed_size) = 0;

  // The field has ended. What waits to be undone there is finished as `end`
  // says, and the next input belongs to another field.
  virtual void RenewLearningContext(LearningEnd end) {}

  // Move ownership of the undo receipt out of the editable converter state.
  // A submitted prefix or a commit with no reversible learning returns zero.
  virtual uint64_t TakeLearningUndoId() { return 0; }
  // Whether a following Finish may also learn an already submitted prefix.
  virtual bool HasSubmittedSegments() const { return false; }
  virtual void RevertLearning(uint64_t id, bool revert_all) {}

  // The text of the history segments: what was committed just before, for as
  // long as the converter still takes it as the text before the cursor (it
  // drops the history when the client reports a different text there). Empty
  // when there is none. Converters without history have none.
  virtual std::string GetHistoryValue() const { return std::string(); }

  // Keep the specified commit's learning and consume only its undo metadata.
  virtual void ConfirmLearning(uint64_t id) {}

  // Delete candidate from user input history.
  // Try to delete the current selected candidate if |id| is not specified.
  // Returns false if the candidate was not found or deletion failed.
  virtual bool DeleteCandidateFromHistory(std::optional<int> id) = 0;

  // Handles the keymap-level DeleteSelectedCandidate action.
  // History-derived candidates lose only their history. Other suppressible
  // regular candidates are registered as suppression words.
  virtual bool DeleteOrSuppressCandidate(std::optional<int> id) {
    (void)id;
    return false;
  }

  // Move the focus of segments.
  virtual void SegmentFocusRight() = 0;
  virtual void SegmentFocusLast() = 0;
  virtual void SegmentFocusLeft() = 0;
  virtual void SegmentFocusLeftEdge() = 0;

  // Resize the focused segment.
  virtual void SegmentWidthExpand(const composer::Composer& composer,
                                  const commands::Context& context) = 0;
  virtual void SegmentWidthShrink(const composer::Composer& composer,
                                  const commands::Context& context) = 0;

  // Move the focus of candidates.
  virtual void CandidateNext(const composer::Composer& composer,
                             const commands::Context& context) = 0;
  virtual void CandidateNextPage() = 0;
  virtual void CandidatePrev() = 0;
  virtual void CandidatePrevPage() = 0;

  // Promotes the currently displayed SUGGESTION list to PREDICTION and focuses
  // |id| without issuing a new prediction request.  This is used when the
  // session intentionally keeps an exact passive-suggestion snapshot visible.
  // Lightweight implementations that do not support this transition can keep
  // the default failure behavior.
  virtual bool FocusSuggestionCandidateWithoutPrediction(int id) {
    (void)id;
    return false;
  }

  // Move the focus to the candidate represented by the id. Return false
  // without changing the conversion or its result if the id is missing.
  virtual bool CandidateMoveToId(int id, const composer::Composer& composer,
                                 bool explicit_selection = false) = 0;
  // Move the focus to the index from the beginning of the current page.
  virtual void CandidateMoveToPageIndex(size_t index) = 0;
  // Move the focus to the candidate represented by the shortcut.  If
  // the shortcut is not bound with any candidate, false is returned.
  virtual bool CandidateMoveToShortcut(char shortcut) = 0;

  // Operation for the candidate list.
  // Retire prediction rows without changing the edit or a conversion list.
  virtual void InvalidatePredictions() {}
  // Project passive rows onto the final preedit. A list consisting only
  // of echoes remains available to explicit prediction, never direct commit.
  virtual bool ProjectSuggestions(const commands::Preedit&, bool) {
    return false;
  }
  virtual bool IsOmittedSuggestion(int) const { return false; }
  virtual bool OnlyRepeatedPreedit() const { return false; }
  virtual bool HasRetiredPrediction() const { return false; }
  virtual void SetCandidateListVisible(bool visible) = 0;
  // Whether the candidate list is open.  Lightweight implementations never
  // open one.
  virtual bool IsCandidateListVisible() const { return false; }

  // Fill protocol buffers and update internal status.
  virtual void PopOutput(const composer::Composer& composer,
                         commands::Output* output) = 0;

  // Fill preedit
  virtual void FillPreedit(const composer::Composer& composer,
                           commands::Preedit* preedit) const = 0;

  // Fill protocol buffers
  virtual void FillOutput(const composer::Composer& composer,
                          commands::Output* output) const = 0;

  // Set setting by the request.
  // Currently this is especially for EngineConverter.
  virtual void SetRequest(std::shared_ptr<const commands::Request> request) = 0;

  // Set setting by the config.
  // Currently this is especially for EngineConverter.
  // |config| is what the user chose. |live_conversion| is whether live
  // conversion works in this session, which can differ from the setting.
  virtual void SetConfig(std::shared_ptr<const config::Config> config,
                         bool live_conversion) = 0;

  // Update the internal state by the context.
  virtual void OnStartComposition(const commands::Context& context) = 0;

  // Clone instance.
  // Callee object doesn't have the ownership of the cloned instance.
  virtual EngineConverterInterface* Clone() const = 0;

  // Equivalent to cloning and cancelling before a passive suggestion.
  virtual std::unique_ptr<EngineConverterInterface> CloneForSuggestion() const {
    std::unique_ptr<EngineConverterInterface> copy(Clone());
    if (copy->IsActive()) copy->Cancel();
    return copy;
  }

  virtual void set_selection_shortcut(
      config::Config::SelectionShortcut selection_shortcut) = 0;

  virtual void set_use_cascading_window(bool use_cascading_window) = 0;

  // Looks up user-dictionary entries whose key is a prefix of |key|.
  virtual void LookupUserDictionaryPrefixEntries(
      absl::string_view key,
      std::vector<UserDictionaryLookupResult>* results) const {
    if (results != nullptr) {
      results->clear();
    }
  }
};

}  // namespace engine
}  // namespace mozc

#endif  // MOZC_ENGINE_SESSION_CONVERTER_INTERFACE_H_
