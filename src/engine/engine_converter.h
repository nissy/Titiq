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

// A class handling the converter as an interface for the session layer.

#ifndef MOZC_ENGINE_ENGINE_CONVERTER_H_
#define MOZC_ENGINE_ENGINE_CONVERTER_H_

#include <cstddef>
#include <cstdint>
#include <limits>
#include <memory>
#include <optional>
#include <string>
#include <vector>

#include "absl/functional/function_ref.h"
#include "absl/strings/string_view.h"
#include "absl/types/span.h"
#include "converter/candidate.h"
#include "converter/converter_interface.h"
#include "converter/reading_search.h"
#include "converter/segments.h"
#include "engine/candidate_list.h"
#include "engine/engine_converter_interface.h"
#include "engine/retry_segment.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "request/conversion_request.h"
#include "transliteration/transliteration.h"

namespace mozc {
namespace engine {

// Class handling ConverterInterface with a session state.  This class
// support stateful operations related with the converter.
class EngineConverter : public EngineConverterInterface {
 public:
  EngineConverter(std::shared_ptr<const ConverterInterface> converter,
                  std::shared_ptr<const commands::Request> request,
                  std::shared_ptr<const config::Config> config);
  explicit EngineConverter(std::shared_ptr<const ConverterInterface> converter);
  EngineConverter(const EngineConverter&) = delete;

  // Checks if the current state is in the state bitmap.
  bool CheckState(States) const override;

  // Indicates if the conversion session is active or not.  In general,
  // Convert functions make it active and Cancel, Reset and Commit
  // functions make it deactive.
  bool IsActive() const override;

  // Returns the default conversion preferences to be used for custom
  // conversion.
  const ConversionPreferences& conversion_preferences() const override;

  // Sends a conversion request to the converter.
  // Brings base class overloads into scope to avoid name hiding.
  using EngineConverterInterface::Convert;
  bool Convert(const composer::Composer& composer,
               const commands::Context& context,
               const ConversionPreferences& preferences) override;
  bool ConvertAndCaptureForCheck(
      const composer::Composer& composer, const commands::Context& context,
      const ConversionPreferences& preferences,
      std::optional<ConversionForCheck>* shown) override;
  bool ConvertWithSurfacePrefix(const composer::Composer& composer,
                                const commands::Context& context,
                                const ConversionPreferences& preferences,
                                const SurfacePrefixConstraint& constraint,
                                SurfacePrefixOutcome* outcome) override;
  std::optional<ConversionForCheck> ConvertForCheck(
      const composer::Composer& composer, const commands::Context& context,
      const ConversionPreferences& preferences,
      const SurfacePrefixConstraint* constraint,
      SurfacePrefixOutcome* outcome) const override;

  // Gets reading text (e.g. from "猫" to "ねこ").
  bool GetReadingText(absl::string_view source_text,
                      std::string* reading) override;

  // Sends a transliteration request to the converter.
  bool ConvertToTransliteration(
      const composer::Composer& composer, const commands::Context& context,
      transliteration::TransliterationType type) override;

  // Converts the current composition to half-width characters.
  // NOTE(komatsu): This function might be merged to ConvertToTransliteration.
  bool ConvertToHalfWidth(const composer::Composer& composer,
                          const commands::Context& context) override;

  // Switches the composition to Hiragana, full-width Katakana or
  // half-width Katakana by rotation.
  bool SwitchKanaType(const composer::Composer& composer,
                      const commands::Context& context) override;

  // Sends a suggestion request to the converter.
  // Brings base class overloads into scope to avoid name hiding.
  using EngineConverterInterface::Suggest;
  bool Suggest(const composer::Composer& composer,
               const commands::Context& context,
               const ConversionPreferences& preferences) override;

  // Sends a prediction request to the converter.
  // Brings base class overloads into scope to avoid name hiding.
  using EngineConverterInterface::Predict;
  bool Predict(const composer::Composer& composer,
               const commands::Context& context,
               const ConversionPreferences& preferences) override;

  // Clears conversion segments, but keep the context.
  void Cancel() override;
  bool CanResumeLiveEditing() const override;
  void CancelForLiveEditing() override;
  bool HasLiveChoices() const override;
  bool HasLiveEdits() const override {
    return live_conversion_ && !live_edits_.empty();
  }
  std::vector<RetrySegment> GetRetrySegments() const override;
  std::unique_ptr<converter::ReadingSearch> SearchReadings(
      const composer::Composer& composer,
      const commands::Context& context) const override;
  std::vector<converter::ParticleChange> FindParticleChanges(
      const composer::Composer& composer, const commands::Context& context,
      absl::FunctionRef<bool()> goes_on) const override;
  bool ConvertKeepingEdits(const composer::Composer& composer,
                           const commands::Context& context,
                           const ConversionPreferences& preferences,
                           bool keep_retried) override;
  void RestoreRetryFocus(size_t reading_offset) override;
  bool ReplaceForRetry(absl::Span<const RetryReplacement> changes) override;
  bool ReplaceReadingForRetry(const RetryReadingChange& change) override;
  bool ShowsRetriedReadingAtEnd() const override;
  bool RestoreTypedReadings() override;

  // Clears conversion segments and the context.
  void Reset() override;

  // Fixes the conversion with the current status.
  ConversionCommit Commit(const composer::Composer& composer,
                          const commands::Context& context) override;

  // Syncs user-modified context.
  void CommitContext(const composer::Composer& composer,
                     const commands::Context& context) override;

  // Fixes the suggestion candidate. Stores the number of characters in the key
  // of the committed candidate to committed_key_size.
  // For example, assume that "日本語" was suggested as a candidate for "にほ".
  // The key of the candidate is "にほんご". Therefore, when the candidate is
  // committed by this function, consumed_key_size will be set to 4.
  // |consumed_key_size| can be very large value
  // (i.e. EngineConverter::kConsumedAllCharacters).
  // In this case all the composition characters are consumed.
  // Examples:
  // - {composition: "にほんご|", value: "日本語", consumed_key_size: 4}
  //   This is usual case of suggestion/composition.
  // - {composition: "にほんg|", value: "日本語",
  //    consumed_key_size: kConsumedAllCharacters}
  //   kConsumedAllCharacters can be very large value.
  // - {composition: "わた|しのなまえ", value: "綿",
  //    consumed_key_size: 2}
  //   (Non-Auto) Partial suggestion.
  //   New composition is "しのなまえ".
  // - {composition: "わたしのなまえ|", value: "私の",
  //    consumed_key_size: 4}
  //   Auto partial suggestion.
  //   Consumed the composition partially and "なまえ" becomes composition.
  // - {composition: "じゅえり", value: "クエリ",
  //    consumed_key_size: 4}
  //   Typing correction.
  //   The value クエリ corresponds to raw composition "じゅえり".
  SuggestionCommit CommitSuggestionByIndex(size_t index,
                                           const composer::Composer& composer,
                                           const commands::Context& context,
                                           size_t* consumed_key_size) override;

  std::optional<int> SelectedPartialPredictionId() const override;
  SuggestionCommit CommitSuggestionById(
      int id, const composer::Composer& composer,
      const commands::Context& context, size_t* consumed_key_size) override;

  // Fixes only the conversion of the first segment, and keep the rest.
  // The caller should delete characters from composer based on returned
  // |committed_key_size|.
  // A zero size means no prefix to delete: the request was rejected,
  // executed a command, or committed the whole conversion.
  // c.f. CommitSuggestionInternal
  ConversionCommit CommitFirstSegment(const composer::Composer& composer,
                                      const commands::Context& context,
                                      size_t* consumed_key_size) override;

  // Does almost the same thing as CommitFirstSegment.
  // The only difference is to fix the segments from the head to the focused.
  ConversionCommit CommitHeadToFocusedSegments(
      const composer::Composer& composer, const commands::Context& context,
      size_t* consumed_key_size) override;

  // Commits the preedit string represented by Composer.
  void CommitPreedit(const composer::Composer& composer,
                     const commands::Context& context) override;
  void CommitPreedit(const composer::Composer& composer,
                     const commands::Context& context,
                     bool mark_preedit_as_reranked) override;
  void CommitPreedit(const composer::Composer& composer,
                     const commands::Context& context,
                     bool mark_preedit_as_reranked,
                     const std::vector<std::string>& segment_keys) override;
  bool GetConversionSegmentKeys(
      std::vector<std::string>* segment_keys) const override;
  std::string GetSelectedPredictionKey() const override;
  bool GetSelectedSegments(
      std::vector<ConversionForCheck::Segment>* segments) const override;
  bool CanPinCandidate(int candidate_id, absl::string_view reading,
                       absl::string_view value) const override;
  bool PromotePinnedCandidate(int candidate_id, absl::string_view reading,
                              absl::string_view value) override;
  bool GetSelectedProperNounSpans(
      std::vector<converter::ProperNounSpan>* spans) const override;
  bool GetSelectedUserDictionarySpans(
      std::vector<converter::UserDictionarySpan>* spans) const override;

  // Commits the specified number of characters at the head of the preedit
  // string represented by Composer.
  // The caller should delete characters from composer based on returned
  // |consumed_key_size|.
  // c.f. CommitSuggestionInternal
  // TODO(yamaguchi): Enhance to support the conversion mode.
  void CommitHead(size_t count, const composer::Composer& composer,
                  size_t* consumed_key_size) override;

  void RenewLearningContext(LearningEnd end) override;
  uint64_t TakeLearningUndoId() override;
  bool HasSubmittedSegments() const override;
  void RevertLearning(uint64_t id, bool revert_all) override;

  std::string GetHistoryValue() const override;

  void ConfirmLearning(uint64_t id) override;

  // Delete candidate from user input history.
  // Try to delete the current selected candidate if |id| is not specified.
  // Returns false if the candidate was not found or deletion failed.
  bool DeleteCandidateFromHistory(std::optional<int> id) override;

  bool DeleteOrSuppressCandidate(std::optional<int> id) override;

  // Moves the focus of segments.
  void SegmentFocusRight() override;
  void SegmentFocusLast() override;
  void SegmentFocusLeft() override;
  void SegmentFocusLeftEdge() override;

  // Resizes the focused segment.
  void SegmentWidthExpand(const composer::Composer& composer,
                          const commands::Context& context) override;
  void SegmentWidthShrink(const composer::Composer& composer,
                          const commands::Context& context) override;

  // Moves the focus of candidates.
  void CandidateNext(const composer::Composer& composer,
                     const commands::Context& context) override;
  void CandidateNextPage() override;
  void CandidatePrev() override;
  void CandidatePrevPage() override;

  bool FocusSuggestionCandidateWithoutPrediction(int id) override;

  // Moves the focus to the candidate represented by the id.
  bool CandidateMoveToId(int id, const composer::Composer& composer,
                         bool explicit_selection = false) override;
  // Moves the focus to the index from the beginning of the current page.
  void CandidateMoveToPageIndex(size_t index) override;
  // Moves the focus to the candidate represented by the shortcut.  If
  // the shortcut is not bound with any candidate, false is returned.
  bool CandidateMoveToShortcut(char shortcut) override;

  // Operation for the candidate list.
  void InvalidatePredictions() override;
  bool ProjectSuggestions(const commands::Preedit& preedit,
                          bool pending) override;
  bool OnlyRepeatedPreedit() const override;
  bool IsOmittedSuggestion(int id) const override;
  bool HasRetiredPrediction() const override { return retired_prediction_; }
  void SetCandidateListVisible(bool visible) override;
  bool IsCandidateListVisible() const override {
    return candidate_list_visible_;
  }

  // Fills protocol buffers and update the internal status.
  void PopOutput(const composer::Composer& composer,
                 commands::Output* output) override;

  // Fills preedit
  void FillPreedit(const composer::Composer& composer,
                   commands::Preedit* preedit) const override;

  // Fills protocol buffers
  void FillOutput(const composer::Composer& composer,
                  commands::Output* output) const override;

  // Sets setting by the request;
  void SetRequest(std::shared_ptr<const commands::Request> request) override;

  // Sets setting by the config;
  void SetConfig(std::shared_ptr<const config::Config> config,
                 bool live_conversion) override;

  // Set setting by the context.
  void OnStartComposition(const commands::Context& context) override;

  // Copies EngineConverter
  EngineConverter* Clone() const override;
  std::unique_ptr<EngineConverterInterface> CloneForSuggestion() const override;

  void set_selection_shortcut(
      config::Config::SelectionShortcut selection_shortcut) override {
    selection_shortcut_ = selection_shortcut;
  }

  void set_use_cascading_window(bool use_cascading_window) override {
    use_cascading_window_ = use_cascading_window;
  }

  // Meaning that all the composition characters are consumed.
  // c.f. CommitSuggestionInternal
  static constexpr size_t kConsumedAllCharacters =
      std::numeric_limits<size_t>::max();

  void LookupUserDictionaryPrefixEntries(
      absl::string_view key,
      std::vector<UserDictionaryLookupResult>* results) const override;

 private:
  struct LearningContext;
  EngineConverter(std::shared_ptr<LearningContext> context,
                  std::shared_ptr<const commands::Request> request,
                  std::shared_ptr<const config::Config> config);

  struct LiveChoice {
    // kRetry: the retry key put it there. It is the user's choice as
    // kExplicit is, but the key itself may replace it again.
    enum class Origin { kExplicit, kRetry, kLinkedNumberWidth };
    converter::Candidate candidate;
    Origin origin;
  };

  // Offsets in the composer's reading (characters). A correction can have
  // a different candidate.key, and a choice can span several raw segments.
  struct ReadingRange {
    size_t begin;
    size_t end;
    std::string key;

    bool Matches(absl::string_view reading) const;
    bool Matches(const Segment& segment, size_t start) const;
    void ShiftLeft(size_t consumed) {
      begin -= consumed;
      end -= consumed;
    }
    bool operator==(const ReadingRange&) const = default;
  };
  ReadingRange ReadingFor(size_t index, size_t span) const;
  struct RemainingFocus;

  struct LiveEdit {
    ReadingRange reading;
    // Resizing a segment fixes its extent only, not its spelling.
    std::optional<LiveChoice> choice;
    // A linked spelling can coexist with a manually edited boundary.
    bool manual_boundary = false;

    bool IsExplicitChoice() const {
      return choice && choice->origin != LiveChoice::Origin::kLinkedNumberWidth;
    }
  };
  // Whether the retry key leaves the word alone, or a part of it: the choice
  // still stands as it was made.
  bool IsFixedForRetry(size_t index) const;
  // Focuses the segment and selects the word. False without that word.
  bool SelectForRetry(const RetryReplacement& change);
  // Selects the candidate of the focused segment. False when the list shows
  // another one of the same spelling.
  bool SelectIdForRetry(size_t id);
  // The conversion as shown: of each segment the candidate selected.
  Segments ShownSegments() const;
  // The raw segments whose reading the retry key does not change.
  std::vector<bool> LockedForRetry() const;
  void RememberLiveChoice(int id);
  void RememberLiveEdit(size_t index, size_t span,
                        std::optional<LiveChoice> choice);
  const LiveEdit* FindLiveEdit(const Segment& segment, size_t begin) const;
  bool IsExplicitLiveChoice(const Segment& segment, size_t begin) const;
  void RestoreLiveEdits(const ConversionRequest& request,
                        Segments* segments) const;

  bool ConvertInternal(const composer::Composer& composer,
                       const commands::Context& context,
                       const ConversionPreferences& preferences,
                       const SurfacePrefixConstraint* constraint,
                       SurfacePrefixOutcome* outcome,
                       std::optional<ConversionForCheck>* shown = nullptr);
  // The state after the segments of a conversion are made.
  bool FinishStartedConversion();
  // The reading's hiragana and katakana on the first page of the list.
  void PlaceKanaCandidates(Segments::range segments);
  // The segments of the conversion with a surface prefix list only the
  // candidates on the prefix's path: adds those of the same segments
  // converted freely (Mozc's own word first) after the prefix's candidate.
  // Return false only if history vetoes a homophone before merging.
  bool AddFreeCandidates(const ConversionRequest& request, Segments* segments,
                         bool reject_history) const;
  // Check the prefix after ranking and exclude its automatic choices
  // from learning.
  bool MarkSurfacePrefixSegments(absl::string_view prefix,
                                 Segments* segments) const;
  // Every request for the user's input starts here (#483).
  ConversionRequestBuilder RequestBuilder(
      const commands::Context& context ABSL_ATTRIBUTE_LIFETIME_BOUND) const;
  ConversionRequest MakeConversionRequest(
      const composer::Composer& composer, const commands::Context& context,
      const ConversionPreferences& preferences,
      bool without_side_effects) const;
  bool PreserveCheckedSegments(const CheckedSegmentPlan& plan,
                               absl::string_view target,
                               Segments* result) const;
  enum class RankingResult { kFailed, kRanked, kPinned };
  std::optional<ConversionForCheck> ExtractForCheck(
      const ConversionPreferences& preferences,
      const ConversionRequest& conversion_request, const Segments& segments,
      RankingResult ranking, bool collect_homophones) const;
  RankingResult FinishConversionRanking(
      const composer::Composer& composer, const commands::Context& context,
      const ConversionPreferences& preferences,
      const ConversionRequest& conversion_request, Segments* segments,
      const SurfacePrefixConstraint* applied = nullptr) const;
  // Fixed candidates are available only for a single conversion segment.
  bool CanUseCandidatePins() const;

  // Uses default copy operator to simply copy all members.
  EngineConverter& operator=(const EngineConverter&) = default;

  friend class EngineConverterTest;

  // Resets the result value stored at the previous command.
  void ResetResult();

  // Resets the session state variables.
  void ResetState(bool keep_live_edits = false);

  // Notifies the converter that the current segment is focused.
  void FocusSelectedCandidate(bool explicit_selection = false);
  void SegmentFocus(int id);

  // Notifies the converter that the current segment is fixed.
  // Sets the segment type to FIXED_VALUE and moves the selected candidate to
  // candidate(0).
  void SegmentFix();
  // Undo the temporary promotion when the segment gets focus again.
  void RestoreSegmentFocus(size_t index);

  // Fixes the choices from the head through last_segment and keeps the rest.
  // Internal implementation for CommitFirstSegment and
  // CommitHeadToFocusedSegment.
  ConversionCommit CommitSegmentsInternal(const composer::Composer& composer,
                                          const commands::Context& context,
                                          size_t last_segment,
                                          size_t* consumed_key_size);
  std::optional<std::vector<int>> MakeCommitSelection(size_t end) const;

  // Gets preedit from segment(index) to segment(index + size).
  void GetPreedit(size_t index, size_t size, std::string* preedit) const;
  // Gets conversion from segment(index) to segment(index + size).
  void GetConversion(size_t index, size_t size, std::string* conversion) const;
  // Gets consumed size of the preedit characters.
  // c.f. CommitSuggestionInternal
  size_t GetConsumedPreeditSize(size_t index, size_t size) const;

  std::optional<converter::Candidate::Command> GetSelectedCommand(
      size_t index, size_t size) const;
  // Performs the command if the command candidate is selected.  True
  // is returned if a command is performed.
  bool MaybePerformCommandCandidate(size_t index, size_t size);

  // Updates internal states and fill result_.
  bool UpdateResult(size_t index, size_t size, size_t* consumed_key_size);

  // Updates ResultTokens of result_.
  void UpdateResultTokens(size_t index, size_t size);

  // Fills the candidate list with the focused segment's candidates.
  // This method does not clear the candidate list before processing.
  // Only the candidates of which id is not existent in the candidate list
  // are appended. Other candidates are ignored.
  void AppendCandidateList();
  // Clears the candidate list and fill it with the focused segment's
  // candidates.
  void UpdateCandidateList();

  // Returns the candidate index to be used by the converter.
  int GetCandidateIndexForConverter(size_t segment_index) const;

  // Puts the suggestions already shown back at the front of the predictions,
  // in their order. The rewriters run again for a prediction and can put
  // another candidate first, but Tab selects the first row on the screen.
  void KeepSuggestionsFirst();

  // If focus_id is pointing to the last of suggestions,
  // call StartPrediction().
  bool MaybeExpandPrediction(const composer::Composer& composer,
                             const commands::Context& context);

  // Returns the value of candidate to be used by the converter.
  std::string GetSelectedCandidateValue(size_t segment_index) const;

  // Returns the candidate to be used by the converter.
  const converter::Candidate& GetSelectedCandidate(size_t segment_index) const;

  // The selected candidate covers this many complete raw segments.
  size_t GetSegmentSpan(size_t segment_index) const;

  // Returns true if the selected candidate on the first segment covers all
  // conversion segments.
  bool IsFullSentenceCandidateSelected() const;

  bool CanLearnSuggestionSegments() const;
  SuggestionCommit CommitSuggestionInternal(const composer::Composer& composer,
                                            const commands::Context& context,
                                            size_t* consumed_key_size);

  void SegmentFocusInternal(size_t segment_index);
  size_t SegmentStart(size_t index) const;
  void ResizeSegmentWidth(const composer::Composer& composer,
                          const commands::Context& context, int delta);

  void FillConversion(commands::Preedit* preedit) const;
  void FillResult(commands::Result* result) const;
  void FillCandidateWindow(commands::CandidateWindow* candidate_window) const;

  // Fills protocol buffers with all flatten candidate words.
  void FillAllCandidateWords(commands::CandidateList* candidates) const;
  void FillIncognitoCandidateWords(commands::CandidateList* candidates) const;

  // Use the active engine state, not the request or session state: a focused
  // suggestion is PREDICTION even when the session itself is CONVERSION.
  bool AllowsLastCandidateSuppression() const {
    return CheckState(SUGGESTION | PREDICTION);
  }

  bool IsEmptySegment(const Segment& segment) const;

  // Handles selected_indices for usage stats.
  void InitializeSelectedCandidateIndices();
  void UpdateSelectedCandidateIndex();
  void UpdateCandidateStats(absl::string_view base_name, int32_t index);
  void CommitSegmentsSize(EngineConverterInterface::State commit_state,
                          const commands::Context& context);
  void CommitSegmentsSize(size_t commit_segments_size);

  // Sets request type and update the engine_converter's state
  void SetRequestType(ConversionRequest::RequestType request_type,
                      ConversionRequest::Options& options);

  std::shared_ptr<const ConverterInterface> converter_;

  // Conversion stats used by converter_.
  Segments segments_;

  // Segments for Text Conversion API to fill incognito_candidate_words
  // Note:
  // Text Conversion API is available in Android Gboard.
  // It provides the converted candidates from the composition texts.
  Segments incognito_segments_;
  size_t segment_index_;

  // Previous suggestions to be merged with the current predictions.
  Segment previous_suggestions_;

  // A part of Output protobuf to be returned to the client side.
  commands::Result result_;

  // Component of the candidate list converted from segments_to result_.
  CandidateList candidate_list_;

  std::shared_ptr<const commands::Request> request_;
  std::shared_ptr<const config::Config> config_;
  // Whether live conversion works here, whatever |config_| says: see
  // SetConfig().
  bool live_conversion_ = false;

  EngineConverterInterface::State state_;

  // Remembers request type to manage state.
  // TODO(team): Check whether we can switch behaviors using state_
  // instead of request_type_.
  ConversionRequest::RequestType request_type_;

  // True only for a candidate focused from the displayed suggestion list.
  // Do not confuse this with a normally generated prediction candidate.
  // Reset on new prediction/conversion, cancel, and commit.
  size_t suggestion_prefix_size_ = 0;
  // Original segment IDs, never row numbers. Keep the segment intact for
  // clicks, learning, clones and a new preedit after a live correction.
  std::vector<size_t> echo_ids_;
  // A policy change may leave one already-selected word in the preedit.
  // It is not an actionable row or a source of further predictions.
  bool retired_prediction_ = false;
  std::optional<Segments::SingleChoice> replacement_;

  // Default conversion preferences.
  ConversionPreferences conversion_preferences_;

  config::Config::SelectionShortcut selection_shortcut_;

  // Selected index data of each segments for usage stats.
  std::vector<int> selected_candidate_indices_;

  // While a segment is unfocused its selected candidate must be first.
  // Remember its original converter ID, not the deduplicated row number.
  struct Promotion {
    int id = 0;
    std::string value;
    uint32_t segment_count = 1;
  };
  std::vector<Promotion> promotions_;

  // Disjoint edits. Merely navigating across a segment does not make it
  // an edit, even though SegmentFix() fixes its value.
  // Without live conversion they only tell the retry key which words are
  // the user's, and end with the conversion: only ConvertKeepingEdits()
  // restores them.
  std::vector<LiveEdit> live_edits_;

  // Indicates whether config_ will be updated by the command candidate.
  converter::Candidate::Command updated_command_;

  // Revision number of client context with which the converter determines when
  // the history segments should be invalidated. See the implementation of
  // OnStartComposition for details.
  int32_t client_revision_;
  // Undo and suggestion clones belong to the same field. Restoring a clone
  // must not restore an expired context for deferred learning.
  std::shared_ptr<LearningContext> learning_context_;

  bool candidate_list_visible_;

  // Mutable values of |config_|.  These values may be changed temporarily per
  // session.
  bool use_cascading_window_;
};

}  // namespace engine
}  // namespace mozc

#endif  // MOZC_ENGINE_ENGINE_CONVERTER_H_
