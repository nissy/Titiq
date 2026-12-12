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

// Session class of Mozc server.

#ifndef MOZC_SESSION_SESSION_H_
#define MOZC_SESSION_SESSION_H_

#include <cstddef>
#include <cstdint>
#include <deque>
#include <memory>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "absl/strings/string_view.h"
#include "absl/time/time.h"
#include "composer/composer.h"
#include "composer/table.h"
#include "engine/engine_interface.h"
#include "engine/zenz_rejection_store.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "session/ime_context.h"
#include "session/keymap.h"
#include "session/zenz_context_assembler.h"
#include "session/zenz_live_corrector.h"
#include "session/zenz_reading_correction.h"
#include "session/zenz_prompt_builder.h"
#include "session/zenz_verify_fixer.h"
#include "transliteration/transliteration.h"

namespace mozc {
namespace session {

class Session {
 public:
  explicit Session(const EngineInterface& engine);
  Session(const Session&) = delete;
  Session& operator=(const Session&) = delete;

  bool SendKey(mozc::commands::Command* command);

  // Check if the input key event will be consumed by the session.
  bool TestSendKey(mozc::commands::Command* command);

  // Perform the SEND_COMMAND command defined commands.proto.
  bool SendCommand(mozc::commands::Command* command);

  // Turn on IME. Do nothing (but the keyevent is consumed) when IME is already
  // turned on.
  bool IMEOn(mozc::commands::Command* command);

  // Turn off IME. Do nothing (but the keyevent is consumed) when IME is already
  // turned off.
  bool IMEOff(mozc::commands::Command* command);

  // Unlike IMEOn/IMEOff, these commands 1) can update composition mode, and
  // 2) are functional even when IME is already turned on/off.
  // TODO(team): Merge these into IMEOn/Off once b/10250883 is fixed.
  bool MakeSureIMEOn(mozc::commands::Command* command);
  bool MakeSureIMEOff(mozc::commands::Command* command);

  bool EchoBack(mozc::commands::Command* command);
  bool EchoBackAndClearUndoContext(mozc::commands::Command* command);
  bool DoNothing(mozc::commands::Command* command);

  // Tries deleting the specified candidate from the user prediction history.
  // The candidate is determined by command.input.command.id, or the current
  // focused candidate if that ....command.id is not specified. If
  // that candidate, as a key value pair, doesn't exist in the user history,
  // nothing happens. Regardless of the result of internal history deletion,
  // invoking this method has the same effect as ConvertCancel() from the
  // viewpoint of session, meaning that the session state gets back to
  // composition.
  bool DeleteCandidateFromHistory(mozc::commands::Command* command);

  // Handles the keymap-level DeleteSelectedCandidate action.
  bool DeleteSelectedCandidate(mozc::commands::Command* command);

  // Resets the composer and clear conversion segments.
  // History segments will not be cleared.
  // Therefore if a user commits "風"(かぜ) and Revert method is called,
  // preedit "ひいた"  will be converted into "邪引いた".
  bool Revert(mozc::commands::Command* command);
  // Explicit keymap action: roll back only the latest still-reversible
  // committed learning, without deleting or restoring application text.
  bool CancelLastLearning(mozc::commands::Command* command);
  // Reset the composer and clear all the segments (including history segments).
  // Therefore preedit "ひいた"  will *not* be converted into "邪引いた"
  // on the situation described above.
  bool ResetContext(mozc::commands::Command* command);

  // Returns the current status such as a composition string, input mode, etc.
  bool GetStatus(mozc::commands::Command* command);

  // Fills Output::Callback with the CONVERT_REVERSE SessionCommand to
  // ask the client to send back the SessionCommand to the server.
  // This function is called when the key event representing the
  // ConvertReverse keybinding is called.
  bool RequestConvertReverse(mozc::commands::Command* command);

  // Generates the normal InsertSpace fallback output and attaches a callback
  // asking the TSF client to reconvert selected application text, if any.
  bool RequestReconvertSelectionOrInsertSpace(
      mozc::commands::Command* command);

  // Begins reverse conversion for the given session.  This function
  // is called when the CONVERT_REVERSE SessionCommand is called.
  bool ConvertReverse(mozc::commands::Command* command);

  // Fills Output::Callback with the Undo SessionCommand to ask the
  // client to send back the SessionCommand to the server.
  // This function is called when the key event representing the
  // Undo keybinding is called.
  bool RequestUndo(mozc::commands::Command* command);

  // Undos the commitment.  This function is called when the
  // UNDO SessionCommand is called.
  bool Undo(mozc::commands::Command* command);

  bool InsertSpace(mozc::commands::Command* command);
  bool InsertSpaceToggled(mozc::commands::Command* command);
  bool InsertSpaceHalfWidth(mozc::commands::Command* command,
                            bool allow_pass_through = true);
  bool InsertSpaceFullWidth(mozc::commands::Command* command);
  bool InsertCharacter(mozc::commands::Command* command);
  void RefreshClientContextAfterCommitForNextInput(
      const mozc::commands::Command& command);
  bool UpdateComposition(mozc::commands::Command* command);
  bool UpdateCompositionInternal(mozc::commands::Command* command);
  bool Delete(mozc::commands::Command* command);
  bool Backspace(mozc::commands::Command* command);
  bool EditCancel(mozc::commands::Command* command);
  bool EditCancelAndIMEOff(mozc::commands::Command* command);

  bool MoveCursorRight(mozc::commands::Command* command);
  bool MoveCursorLeft(mozc::commands::Command* command);
  bool MoveCursorToEnd(mozc::commands::Command* command);
  bool MoveCursorToBeginning(mozc::commands::Command* command);
  bool MoveCursorTo(mozc::commands::Command* command);
  bool Convert(mozc::commands::Command* command);
  // Starts conversion not using user history.  This is used for debugging.
  bool ConvertWithoutHistory(mozc::commands::Command* command);
  bool ConvertNext(mozc::commands::Command* command);
  bool ConvertPrev(mozc::commands::Command* command);
  // Shows the next page of candidates.
  bool ConvertNextPage(mozc::commands::Command* command);
  // Shows the previous page of candidates.
  bool ConvertPrevPage(mozc::commands::Command* command);
  bool ConvertCancel(mozc::commands::Command* command);
  // Space on a prediction chosen: the conversion candidates of its reading.
  // False when no prediction is chosen.
  bool ConvertChosenPredictionReading(mozc::commands::Command* command);
  bool PredictAndConvert(mozc::commands::Command* command);
  // Note: Commit() also triggers zero query suggestion.
  // TODO(team): Rename this method to CommitWithZeroQuerySuggest.
  bool Commit(mozc::commands::Command* command);
  bool CommitNotTriggeringZeroQuerySuggest(commands::Command* command);
  bool CommitFirstSuggestion(mozc::commands::Command* command);
  // Select a candidate located by input.command.id and commit.
  bool CommitCandidate(mozc::commands::Command* command);

  // Commits only the first segment.
  bool CommitSegment(mozc::commands::Command* command);
  // Commits some characters at the head of the preedit.
  bool CommitHead(size_t count, mozc::commands::Command* command);
  // Commits preedit if in password mode.
  bool CommitIfPassword(mozc::commands::Command* command);

  bool SegmentFocusRight(mozc::commands::Command* command);
  bool SegmentFocusLeft(mozc::commands::Command* command);
  bool SegmentFocusLast(mozc::commands::Command* command);
  bool SegmentFocusLeftEdge(mozc::commands::Command* command);
  bool SegmentWidthExpand(mozc::commands::Command* command);
  bool SegmentWidthShrink(mozc::commands::Command* command);

  // Selects the transliteration candidate.  If the current state is
  // composition, candidates will be generated with only translitaration
  // candidates.
  bool ConvertToHiragana(mozc::commands::Command* command);
  bool ConvertToFullKatakana(mozc::commands::Command* command);
  bool ConvertToHalfKatakana(mozc::commands::Command* command);
  bool ConvertToFullASCII(mozc::commands::Command* command);
  bool ConvertToHalfASCII(mozc::commands::Command* command);
  bool ConvertToHalfWidth(mozc::commands::Command* command);
  // Switch the composition to Hiragana, full-width Katakana or
  // half-width Katakana by rotation.
  bool SwitchKanaType(mozc::commands::Command* command);

  // Select the transliteration candidate if the current status is
  // conversion.  This is same with the above ConvertTo functions.  If
  // the current state is composition, the display mode is changed to the
  // transliteration and the composition state still remains.
  bool DisplayAsHiragana(mozc::commands::Command* command);
  bool DisplayAsFullKatakana(mozc::commands::Command* command);
  bool DisplayAsHalfKatakana(mozc::commands::Command* command);
  bool TranslateFullASCII(mozc::commands::Command* command);
  bool TranslateHalfASCII(mozc::commands::Command* command);
  bool TranslateHalfWidth(mozc::commands::Command* command);
  bool ToggleAlphanumericMode(mozc::commands::Command* command);

  // Switch the composition mode.
  bool CompositionModeHiragana(mozc::commands::Command* command);
  bool CompositionModeFullKatakana(mozc::commands::Command* command);
  bool CompositionModeHalfKatakana(mozc::commands::Command* command);
  bool CompositionModeFullASCII(mozc::commands::Command* command);
  bool CompositionModeHalfASCII(mozc::commands::Command* command);
  bool CompositionModeSwitchKanaType(mozc::commands::Command* command);

  // Specify the input field type.
  bool SwitchInputFieldType(mozc::commands::Command* command);

  // Let client launch config dialog
  bool LaunchConfigDialog(mozc::commands::Command* command);

  // Let client launch dictionary tool
  bool LaunchDictionaryTool(mozc::commands::Command* command);

  // Let client launch word register dialog
  bool LaunchWordRegisterDialog(mozc::commands::Command* command);

  // Undo if pre-composition is empty. Rewind KANA cycle otherwise.
  bool UndoOrRewind(mozc::commands::Command* command);

  // Stops key toggling in the composer.
  bool StopKeyToggling(mozc::commands::Command* command);

  // Special IME action key on mobile, such as Search, Send, Go, and Next
  // keys.
  bool ImeAction(mozc::commands::Command* command);

  bool ReportBug(mozc::commands::Command* command);

  void SetConfig(std::shared_ptr<const mozc::config::Config> config);

  void SetKeyMapManager(
      std::shared_ptr<const mozc::keymap::KeyMapManager> key_map_manager);

  void SetRequest(std::shared_ptr<const mozc::commands::Request> request);

  void SetConfig(mozc::config::Config config) {
    SetConfig(std::make_shared<const config::Config>(std::move(config)));
  }

  void SetRequest(mozc::commands::Request request) {
    SetRequest(
        std::make_shared<const mozc::commands::Request>(std::move(request)));
  }

  void SetTable(std::shared_ptr<const mozc::composer::Table> table);

  // Set client capability for this session.  Used by unittest.
  void set_client_capability(mozc::commands::Capability capability);

  // Set application information for this session.
  void set_application_info(mozc::commands::ApplicationInfo application_info);

  // Get application information
  const mozc::commands::ApplicationInfo& application_info() const;

  // Return the time when this instance was created.
  absl::Time create_session_time() const;

  // return 0 (default value) if no command is executed in this session.
  absl::Time last_command_time() const;

  // TODO(komatsu): delete this function.
  // For unittest only
  mozc::composer::Composer* get_internal_composer_only_for_unittest();

  const ImeContext& context() const;

 private:
  friend class SessionTestPeer;

  struct PassiveSuggestionSnapshot {
    commands::CandidateWindow candidate_window;
    std::unique_ptr<ImeContext> context;
  };

  // One continuation per IME session. Invalidated on every physical key.
  // Never retain a pointer to a stack-allocated commands::Command.
  keymap::CommandSequence pending_command_sequence_;
  uint32_t command_sequence_generation_ = 0;
  bool command_sequence_waits_for_reconversion_ = false;
  std::string pending_command_sequence_key_;

  std::unique_ptr<ImeContext> context_;

  // Captured at session creation, independent of per-command capabilities
  // and ImeContext snapshots used by Undo.
  bool suppress_live_conversion_ = false;

  // True only while ordinary composition is displaying a passive suggestion
  // that was intentionally held across unresolved trailing Roman input.
  bool composition_holds_passive_suggestion_ = false;

  // True while the current CONVERSION state was started by live conversion.
  // In this mode, ordinary character input should keep editing the underlying
  // composition instead of committing the conversion.
  bool live_conversion_active_ = false;

  // The text shown on the focused segment of the conversion was not chosen
  // from its list, and the list is closed: a key moved to, resized or left a
  // segment (see KeepsShownForConvertNext), changed the kind of characters,
  // or waited for Space's check of Zenz's, which had not shown the
  // conversion yet.  The next Space, ↓, Shift+Space or ↑ opens the list with
  // that text chosen (see OpensListOnShownText).  Set by the last key only:
  // any other key or command ends it.
  bool shown_not_chosen_ = false;
  // With shown_not_chosen_: the conversion is what live conversion showed
  // while typing, with only kinds of characters changed since (the Kana key
  // twice, Ctrl+J and the like).  Backspace cuts a character, as while
  // typing.  Set by the last key only.
  bool kind_changed_while_typing_ = false;
  // Set by a key that changed the kind of characters of the composition
  // (Ctrl+J, F7 and the like): Space, ↓, Shift+Space and ↑ convert the
  // reading with that text shown, and open the list on it.  Ends with the composition, and with
  // an edit of it (see EditsComposition) or a command on it.
  bool character_kind_chosen_ = false;

  // The composition as typed before Space chose a prediction's reading
  // (ConvertChosenPredictionReading), with that reading: Esc or the
  // Backspace that cancels goes back to what was typed, not to the reading.
  // Another edit, a commit or a new conversion forgets it.
  std::optional<composer::Composer> typed_before_chosen_prediction_;
  std::string chosen_prediction_reading_;

  // Passive suggestion window currently associated with live conversion output.
  // Zenz callbacks and other re-outputs of live conversion do not regenerate
  // suggestions; this cache keeps the passive suggestion window stable there.
  commands::CandidateWindow live_conversion_suggestion_candidate_window_;

  // Exact cloned context that produced the passive suggestion window above.
  // Candidate IDs in that window belong to this converter state, not to the
  // real live-conversion converter which intentionally remains in CONVERSION.
  std::unique_ptr<ImeContext> live_conversion_suggestion_context_;

  // True only when the active live-conversion passive suggestion is an exact
  // held snapshot from before the current unresolved Roman suffix.
  bool live_conversion_holds_passive_suggestion_ = false;

  // The reading used for the latest successful live conversion.
  std::string live_conversion_key_;

  // The raw preedit string at the time of the latest successful live
  // conversion. This is used to compute the pending raw suffix.
  std::string live_conversion_preedit_;

  // The visible converted preedit generated by the latest live conversion.
  // This is used as the stable converted prefix when the composition is shown
  // without a fresh conversion (e.g. a transient sokuon).
  std::string live_conversion_value_;

  // The full preedit generated by the latest successful live conversion.
  // The pending display reuses its segment structure and annotations
  // to avoid display-attribute flicker.
  commands::Preedit live_conversion_preedit_output_;

  // A presentation-only basis used while ordinary character input continues
  // from a visible Zenz/deferred result.  The live_conversion_* fields remain
  // the Mozc baseline for Zenz validation/fallback; this state exists only so
  // pending preedit output extends what the user actually saw rather than
  // leaking the hidden Mozc surface.
  struct StablePresentationSpan {
    std::string key;
    std::string raw_preedit;
    std::string value;
    commands::Preedit::Segment preedit_segment;
  };

  struct PendingLiveConversionPresentation {
    std::string key;
    std::string raw_preedit;
    std::string value;
    commands::Preedit preedit_output;

    // Leading reading/value spans whose correspondence was already proven by
    // the Mozc result that existed when this presentation was visible.  These
    // spans may survive a later converter re-segmentation as long as their
    // reading still matches the current composition at the same position.
    std::vector<StablePresentationSpan> stable_spans;
  };
  std::optional<PendingLiveConversionPresentation>
      pending_live_conversion_presentation_;

  // Live conversion's new text waits for Zenz's check before it is shown;
  // until then the display before it stays (typed keys still show at once).
  // Set while that check runs.
  struct HeldLiveConversionDisplay {
    // What stays on the screen.
    commands::Preedit preedit;
    absl::Time since;
    // What that display was built from, put back when the check is dropped
    // before its text is shown.
    std::optional<PendingLiveConversionPresentation> presentation;
    std::string key;
    std::string raw_preedit;
    std::string value;
    commands::Preedit preedit_output;
    // Held by Backspace or Delete: nothing is converted or checked again
    // while the reading is cut.  Typing goes on from the display; another
    // operation lets it go (see ReleaseLiveDisplayHeldForDeletion()).
    bool deleting = false;
  };
  std::optional<HeldLiveConversionDisplay> held_live_conversion_display_;
  // The check's end that SettleZenzCheck() dropped, for an operation that
  // gives no text (see OutputSettledZenzCheckIfNone()).
  std::optional<commands::Output> settled_zenz_check_output_;

  // A text and Zenz's changes to Mozc's text that the next commit decides on:
  // a commit of exactly that text decides on all of them, otherwise each is
  // decided by what the committed segments show where it is.
  struct ZenzRejectionCandidate {
    std::string value;
    std::vector<engine::ZenzPlacedChange> changes;
  };
  // Ctrl+Delete brought back Mozc's text (`value`) from Zenz's fix.
  std::optional<ZenzRejectionCandidate> zenz_rejection_reverted_;
  // Space's conversion (live conversion off, or a reconversion) shows Zenz's
  // fix: `shown`, and what Ctrl+Delete brings back and turns down.
  struct ZenzSpaceFix {
    std::string shown;
    ZenzRejectionCandidate mozc;
    engine::ConversionPreferences preferences;
  };
  std::optional<ZenzSpaceFix> zenz_space_fix_;
  // The changes Ctrl+Delete put back in this composition: Zenz does not make
  // them again while it is typed on.
  std::vector<engine::ZenzChange> zenz_reverted_changes_;
  // The operation being handled came while Zenz's check went on, before its
  // fix was seen (IsZenzFixUnseen() when it came).
  bool zenz_key_fix_unseen_ = false;
  // Fixes (`value`, Zenz's text) not made because they were turned down.
  std::vector<ZenzRejectionCandidate> zenz_rejection_withheld_;
  // An Undo entry was pushed since the last UpdateZenzRejections(): the
  // commit it makes keeps what it did to the turned-down changes there.
  bool zenz_undo_entry_pushed_ = false;
  // The changes waiting for a commit, as they were just before a partial
  // commit: kept with its Undo entry (KeepZenzTurnDownBeforePartialCommit()),
  // whose Undo brings the whole conversion back.
  struct ZenzTurnDownCandidates {
    std::optional<ZenzRejectionCandidate> reverted;
    std::vector<ZenzRejectionCandidate> withheld;
  };
  // The selected segments just before a commit from the conversion, while a
  // turn-down waits for the commit.
  std::vector<engine::ZenzSegment> zenz_commit_segments_;

  // Set only after an explicit conversion Cancel command, such as Esc or Ctrl+Z
  // in the default keymap.  If the user commits the unchanged hiragana preedit
  // immediately after that cancel, the raw preedit should be learned like an
  // explicitly selected non-default candidate, matching F6 -> Enter behavior.
  bool pending_reranked_preedit_commit_after_convert_cancel_ = false;
  std::string pending_reranked_preedit_commit_key_;
  std::string pending_reranked_preedit_commit_value_;
  std::vector<std::string> pending_reranked_preedit_commit_segment_keys_;

  struct PendingZenzLiveCorrection {
    uint32_t generation = 0;
    std::string key;
    std::string left_context;
    std::string context_class;
    std::string mozc_value;
    std::string symbol_style_source;
    std::string prompt;
    // Typing/spelling corrections visible in the Mozc baseline. The prompt
    // uses their corrected reading, and the result must keep their surfaces.
    std::vector<ReadingCorrectionSpan> reading_corrections;
    absl::Time issued_at;
    bool pending = false;
    bool submitted = false;
    uint32_t poll_count = 0;
    bool keep_kanji_words = false;
    std::optional<ZenzVerifyFixer> verify_fixer;
    // The preferences of the conversion checked.
    engine::ConversionPreferences preferences;
    // The user's words in Mozc's text: a fix must keep each of them.
    std::vector<std::string> user_words;
    // The same words where they are in Mozc's reading
    // (ZenzVerifyProtectedWords()), from the conversion the check started
    // from, for comparing with the fix's without converting Mozc's again.
    std::vector<std::pair<size_t, std::string>> user_word_places;
    // Started by Space with live conversion off: the composition stays until
    // the check ends, then the conversion (fixed or Mozc's) is shown.
    bool space = false;
    bool space_show_candidate_window = false;
    // Started by reconversion: Space's check, whatever the live conversion
    // setting.
    bool reconversion = false;
    // The segments of each sentence the check went through, Mozc's first:
    // a fix's changes are between them.
    std::vector<std::pair<std::string, std::vector<engine::ZenzSegment>>>
        sentence_segments;
    // Fixes not made because the user turned them down.
    std::vector<ZenzRejectionCandidate> withheld;
  };

  uint32_t zenz_live_generation_ = 0;
  // The scorer said it does not answer checks.  Held until the client sees
  // that scorer replaced (ZenzClient::RefusesVerify()).
  bool zenz_verify_unsupported_ = false;
  // The client said the input is a password's: the Mac does under Secure
  // Event Input.  Taken from the last command that sent a context.
  bool zenz_password_input_ = false;
  // Zenz was dropped while its text was on screen (a fix, or the display
  // held while a check ran): the field turned into a password's, or
  // SetConfig() turned Zenz or live conversion off.  The text shown
  // (`second`, read `first`) is what a commit by the operation commits; any
  // other operation shows Mozc's text.  Only for the operation that redraws
  // the screen (see KeepZenzDroppedShownUntilRedrawn()).
  std::optional<std::pair<std::string, std::string>> zenz_dropped_shown_;
  // zenz_dropped_shown_ for the next operation: set by SetConfig(), which
  // gives no output, and kept over an operation that did not redraw the
  // screen (GET_STATUS): the screen keeps the text until one does.
  std::optional<std::pair<std::string, std::string>> zenz_dropped_shown_next_;
  PendingZenzLiveCorrection pending_zenz_live_;

  // Whether a fix's conversion may be taken: not if it makes a change the
  // user turned down (that is kept for the commit to decide on). Keeps its
  // segments when it may.
  bool TakeZenzFixUnlessTurnedDown(absl::string_view sentence,
                                   const engine::ConversionForCheck& converted,
                                   PendingZenzLiveCorrection* pending) const;

  struct PendingDirectCommitLearning {
    bool pending = false;
    std::string key;
    std::string value;
    std::string reason;

    // Snapshot immediately after normal CommitInternal().
    // It preserves the converter's revert_id and committed Segments so that
    // delayed cancellation can revert the original rich Mozc learning even
    // after the current converter is reset by CommitStringDirectly().
    std::unique_ptr<ImeContext> revert_context;
  };

  PendingDirectCommitLearning pending_direct_commit_learning_;

  uint32_t zenz_live_visible_generation_ = 0;
  // The generation of a fix that Space or ↓ kept shown because Mozc could
  // not write it: the next Space or ↓ on it opens Mozc's list instead.
  uint32_t zenz_fix_kept_by_convert_next_ = 0;
  std::string zenz_live_key_;
  std::string zenz_live_display_key_;
  std::string zenz_live_value_;
  std::string zenz_live_mozc_value_;
  // Zenz's changes to Mozc's text shown.
  std::vector<engine::ZenzPlacedChange> zenz_live_changes_;
  commands::Preedit zenz_live_preedit_output_;
  // Corrections kept by the visible Zenz result, and their byte offsets in
  // zenz_live_value_.
  std::vector<ReadingCorrectionSpan> zenz_live_reading_corrections_;
  std::vector<size_t> zenz_live_reading_correction_offsets_;

  // Reading/value spans that were proven by an earlier Mozc presentation and
  // are still valid for the currently visible Zenz result.  Unlike the latest
  // Mozc segmentation, these spans are intentionally persistent: a later
  // conversion may merge or split segments without invalidating an unchanged
  // leading reading/value correspondence.
  std::vector<StablePresentationSpan> zenz_live_stable_spans_;

  ZenzContextAssembler zenz_context_assembler_;
  std::unique_ptr<ZenzLiveCorrector> zenz_live_corrector_;

  struct UndoEntry {
    std::unique_ptr<ImeContext> context;
    bool revert_converter_on_undo = true;
    // What waited for the commit, for a partial commit; nothing otherwise.
    std::optional<ZenzTurnDownCandidates> zenz_turn_down;
    // What the commit did to the turned-down changes, and the store's
    // generation then (a Clear() since leaves them as they are).
    std::vector<engine::ZenzChange> zenz_rejections_added;
    std::vector<engine::ZenzChange> zenz_rejections_removed;
    uint64_t zenz_rejections_generation = 0;
  };

  // Undo stack. *begin is the oldest, and *back is the newest.
  std::deque<UndoEntry> undo_contexts_;

  std::unique_ptr<ImeContext> CreateContext(
      const EngineInterface& engine) const;

  void PushUndoContext();
  void PushDirectCommitUndoContext();
  void PopUndoContext();
  bool ShouldRevertConverterOnUndo() const;
  // Clear the undo context.
  // This should be called when the composer's preedit or cursor position
  // is updated by non-undo related operations. This achieves intuitive
  // behavior, which clears the undo context on the user's edit operation.
  void ClearUndoContext();
  bool HasUndoContext() const;

  // Returns true if |key| is assigned to Cancel in the current composition or
  // conversion keymap.
  bool IsCancelKeyForCompositionOrConversion(
      const mozc::commands::KeyEvent& key) const;

  // Set command.output.status.undo_available to true if HasUndoContext()==true.
  // Otherwise no-op.
  // Some code treats empty Status and default Status differently so
  // we don't want to create a new Status instance if not required.
  void MaybeSetUndoStatus(commands::Command* command) const;

  // Return true if full width space is preferred in the given new input
  // state than half width space. When |input| does not have new input mode,
  // the current mode will be considered.
  bool IsFullWidthInsertSpace(const mozc::commands::Input& input) const;

  bool EditCancelOnPasswordField(mozc::commands::Command* command);

  void MaybeSetPendingRerankedPreeditCommitAfterConvertCancel();
  void ClearPendingRerankedPreeditCommitAfterConvertCancel();
  bool ShouldMarkPreeditCommitAsRerankedAfterConvertCancel() const;
  bool ShouldMarkPreeditCommitAsRerankedAfterConvertCancel(
      const composer::Composer& composer) const;
  bool CommitPendingRerankedPreeditAfterConvertCancelForDirectCommit(
      const composer::Composer& composer,
      const commands::Context& context,
      absl::string_view reason);

  bool ConvertToTransliteration(
      mozc::commands::Command* command,
      mozc::transliteration::TransliterationType type);

  // Select a candidate located by input.command.id.  This command
  // would not be used from SendKey but used from SendCommand because
  // it requires the argument id.
  bool SelectCandidate(mozc::commands::Command* command);

  // Validate a visible conversion candidate before persisting a user pin.
  bool UpdatePinnedCandidate(mozc::commands::Command* command, bool pin);

  // Calls EngineConverter::ConmmitHeadToFocusedSegments()
  // and deletes characters from the composer.
  void CommitHeadToFocusedSegmentsInternal(const commands::Context& context);

  // Commits without EngineConverter.
  void CommitCompositionDirectly(commands::Command* command);
  std::pair<std::string, std::string>
  GetDirectCommitStringsWithDirectCommitSuffixFallback(
      const composer::Composer& composer_before_insert,
      const commands::KeyEvent& key) const;
  void CommitSourceTextDirectly(commands::Command* command);
  void CommitRawTextDirectly(commands::Command* command);
  void CommitStringDirectly(absl::string_view key, absl::string_view preedit,
                            commands::Command* command);
  bool CommitInternal(commands::Command* command,
                      bool trigger_zero_query_suggest);

  // Calls EngineConverter::Suggest if the condition is applicable to
  // call it.  True is returned when EngineConverter::Suggest is
  // called and results exist.  False is returned when
  // EngineConverter::Suggest is not called or no results exist.
  bool Suggest(const mozc::commands::Input& input);

  // Commands like EditCancel should restore the original string used for
  // the reverse conversion without any modification.
  // Returns true if the |source_text| is committed to cancel reconversion.
  // Returns false if this function has nothing to do.
  bool TryCancelConvertReverse(mozc::commands::Command* command);

  // Set the focus to the candidate located by input.command.id.  This
  // command would not be used from SendKey but used from SendCommand
  // because it requires the argument id.  The difference from
  // SelectCandidate is that HighlightCandidate does not close the
  // candidate window while SelectCandidate closes the candidate
  // window.
  bool HighlightCandidate(mozc::commands::Command* command);

  // The internal implementation of both SelectCandidate and HighlightCandidate.
  bool SelectCandidateInternal(mozc::commands::Command* command);

  // If the command is a shortcut to select a candidate from a list,
  // Process it and return true, otherwise return false.
  bool MaybeSelectCandidate(mozc::commands::Command* command);

  // Live conversion.
  bool MaybeStartLiveConversion(mozc::commands::Command* command);
  // When Zenz checks the new text, the display on the screen stays until the
  // check ends: the converted words before it and the kana typed since.
  bool MaybeStartLiveConversionInternal(
      mozc::commands::Command* command,
      PassiveSuggestionSnapshot* held_suggestion, bool deleting = false);
  // After Backspace or Delete: the words shown whose reading is left stay,
  // the rest of the reading is shown as kana, and nothing is checked.
  bool MaybeStartLiveConversionWhileDeleting(mozc::commands::Command* command);
  bool IsLiveDisplayHeldForDeletion() const;
  // An operation other than cutting or typing the reading acts on the live
  // conversion: the display held for deletion is let go.  A commit by the
  // operation commits that display (see zenz_dropped_shown_).  With `check`,
  // Zenz checks the new text while the display stays, as after typing, and
  // the operation waits for the check as usual (see SettleZenzCheck()).
  void ReleaseLiveDisplayHeldForDeletion(bool check);
  // What is on the screen, for Backspace, Delete and typing: the display held
  // for deletion, or what CaptureShownLiveConversionPresentationForEditing()
  // gives.  The held display is put back first.
  std::optional<PendingLiveConversionPresentation>
  TakeShownLiveConversionPresentationForEditing(bool without_zenz);
  // The held display stays: what it was built from becomes the live
  // conversion's again.
  void RestoreHeldLiveConversionDisplay();
  // The spans of `value` made by `segments` (a conversion's words), as far as
  // their readings are the reading typed now.
  std::vector<StablePresentationSpan> StablePresentationSpansOf(
      const std::vector<engine::ZenzSegment>& segments,
      absl::string_view value) const;
  static size_t SpansValueLength(
      const std::vector<StablePresentationSpan>& spans);
  // While Zenz checks, an operation that acts on the conversion waits for
  // the check, and one that changes the reading acts on what is shown.  The
  // same rule for live conversion on and off; decided where keys and
  // commands come in, before they are handled:
  //   SendCommand: ZenzCheckWaitsForCommand()
  //   SendKey with Space's check (live conversion off): every key, since
  //     every key acts on Space's conversion
  //   SendKeyConversionState (live conversion on): ZenzCheckWaitsForKey()
  // The wait is at most the check's own limit (Space's 80 ms, the held
  // display's 300 ms); then what Zenz answered is shown, or Mozc's text.
  // `shown`, when given, gets the output of the check's end (what is shown
  // then); otherwise it is dropped, for the operation's own output.
  void SettleZenzCheck(commands::Command* shown = nullptr);
  // When SettleZenzCheck() dropped the check's end and the operation gave no
  // text, gives the check's end (what is shown now).
  void OutputSettledZenzCheckIfNone(commands::Command* command);
  // While the live text is checked, gives what is shown (the held display,
  // the fix, or the live text), not the converter's text.
  void OutputShownWhileZenzChecks(commands::Command* command);
  // Commands that commit the conversion or move in it.
  static bool ZenzCheckWaitsForCommand(
      commands::SessionCommand::CommandType type);
  // Commands that neither use nor change the conversion: Space's check goes
  // on (the others drop it, and act on the kana shown).
  static bool ZenzCheckKeptByCommand(
      commands::SessionCommand::CommandType type);
  bool ZenzCheckWaitsForKey(keymap::ConversionState::Commands key_command,
                            const commands::KeyEvent& key) const;
  // Makes the converter hold Zenz's visible fix, so that moving among the
  // segments and candidates works on the checked text.  False when Mozc
  // cannot write the fix (then Mozc's live text, which Zenz checked).
  bool PromoteVisibleZenzFixToConversion();
  // A conversion key after which the text shown on the focused segment is
  // still one nobody chose (see shown_not_chosen_).
  static bool KeepsShownForConvertNext(
      keymap::ConversionState::Commands key_command);
  // The one decision for the first Space, ↓, Shift+Space or ↑ (the next or
  // the previous candidate): when the text shown was not chosen from the
  // list (live conversion shows it, or shown_not_chosen_), the key opens the
  // list on the first page with that text chosen, and moves nothing.  The
  // next one goes down or up the list.
  bool OpensListOnShownText(const keymap::KeyMapManager& keymap,
                            const commands::KeyEvent& binding_key,
                            keymap::ConversionState::Commands key_command,
                            const keymap::CommandSequence& sequence,
                            bool is_prediction, bool shown_not_chosen) const;
  // Opens the list with the text shown chosen: live conversion becomes an
  // ordinary conversion of it (Zenz's fix kept when Mozc can write it); a
  // kind of characters shown, in the list's last entry, is chosen among the
  // candidates themselves when it is there.
  bool OpenListOnShownText(commands::Command* command);
  // A key that commits (a segment, or before a space) while Zenz's fix is
  // shown that Mozc cannot write: the shown text is committed as Enter
  // does, then the space.  False for the other keys.
  bool CommitShownZenzFixForKey(keymap::ConversionState::Commands key_command,
                                const keymap::CommandSequence& sequence,
                                commands::Command* command);
  // The live conversion becomes an ordinary conversion of the checked text,
  // as the conversion keys make it.
  void PromoteLiveConversionForConversionCommand();
  // The one decision whether Zenz works on this input at all: not in a
  // password field (the composer's type, or the client's context).  Neither
  // checks, nor the text before, nor turn-downs read or written.  Mozc's own input is not changed by it.
  bool IsZenzAllowedForInput() const;
  // Zenz is checking and its fix is not on screen yet (live: no fix shown;
  // Space: the conversion is being checked).
  bool IsZenzFixUnseen() const;
  // Takes the field's type from the context the client sent, if any.
  void NoteZenzInputField(const commands::Input& input);
  // The text live conversion shows now, Zenz's while it is on screen (a
  // fix, or the display held while a check runs); empty with none.
  std::string ShownLiveConversionText();
  // Commits zenz_dropped_shown_, if any.
  bool CommitZenzDroppedShown(commands::Command* command);
  // At the end of an operation: zenz_dropped_shown_ is kept for the next
  // one while the screen still shows it, i.e. the operation's output did not
  // redraw the composition and the reading is the same.
  void KeepZenzDroppedShownUntilRedrawn(const commands::Command& command);
  // The turned-down changes may be read / written here.
  bool CanReadZenzMemory() const;
  bool CanWriteZenzMemory() const;
  // Waits for the running check's answer until `wait_end`; true when it is
  // there.
  bool WaitForZenzCheckAnswer(absl::Time wait_end);
  bool MaybeScheduleLiveConversion(
      mozc::commands::Command* command,
      PassiveSuggestionSnapshot* held_suggestion = nullptr);
  // Outputs again what is shown now (the live conversion, a Zenz fix, or the
  // composition), consuming the command.
  bool OutputShownLiveConversion(mozc::commands::Command* command);
  void ClearLiveConversionState();
  void CancelLiveConversionForEditing();
  // Starts prediction candidate selection from a live-conversion-backed
  // CONVERSION state.  Other conversion keys keep following their existing
  // keymap-defined conversion path, while Tab-style prediction keys focus
  // prediction candidates.
  bool PredictAndConvertFromLiveConversion(mozc::commands::Command* command);
  // With live conversion, the prediction list is one segment; → and ← leave
  // it for the ordinary conversion of the same reading, segment by segment.
  bool LeavePredictionForSegments(mozc::commands::Command* command,
                                  bool focus_last);
  // Adds a non-focused suggestion candidate window to live-conversion output
  // without mutating the real converter state.  This keeps live conversion as a
  // CONVERSION state for normal conversion keys while still showing passive
  // suggestions.
  bool CaptureVisiblePassiveSuggestionSnapshot(
      PassiveSuggestionSnapshot* snapshot) const;
  bool AttachPassiveSuggestionSnapshot(
      const mozc::commands::Input& input,
      PassiveSuggestionSnapshot* snapshot,
      mozc::commands::Output* output);
  // Focus the actual displayed passive-suggestion list, held or freshly made.
  bool FocusDisplayedPassiveSuggestion(mozc::commands::Command* command);
  bool AttachLiveConversionSuggestionCandidateWindow(
      const mozc::commands::Input& input,
      mozc::commands::Output* output);
  bool AttachCachedLiveConversionSuggestionCandidateWindow(
      mozc::commands::Output* output);
  bool CommitLiveConversionResult(mozc::commands::Command* command);
  bool OutputPendingLiveConversion(mozc::commands::Command* command) const;
  bool OutputPendingLiveConversionWithPresentation(
      mozc::commands::Command* command,
      const PendingLiveConversionPresentation* presentation,
      PendingLiveConversionPresentation* stable_presentation) const;
  std::vector<StablePresentationSpan> BuildStablePresentationSpans(
      absl::string_view visible_value) const;
  std::vector<StablePresentationSpan> MergeStablePresentationSpans(
      absl::string_view visible_value,
      const std::vector<StablePresentationSpan>& previous_spans) const;
  std::optional<PendingLiveConversionPresentation>
  CapturePendingLiveConversionPresentationForContinuedInput() const;
  // The same for Backspace and Delete, also when Mozc's own text is shown.
  std::optional<PendingLiveConversionPresentation>
  CaptureShownLiveConversionPresentationForEditing(
      bool without_zenz = false) const;

  // zenz live correction.
  bool MaybeScheduleZenzLiveCorrection(mozc::commands::Command* command);
  bool ResumeCommandSequence(mozc::commands::Command* command);
  void AttachZenzLiveCorrectionStartCallback(
      mozc::commands::Command* command) const;
  void AttachZenzLiveCorrectionPollCallback(
      mozc::commands::Command* command) const;
  bool ApplyZenzLiveCorrection(mozc::commands::Command* command);
  bool AdvancePendingZenzLiveCorrection(
      mozc::commands::Command* command,
      bool refresh_output_on_submit);
  bool IsCurrentZenzLiveCorrectionCallback(
      const mozc::commands::Command& command) const;
  bool OutputCurrentLiveConversionWithZenzPending(
      mozc::commands::Command* command);
  bool OutputCurrentLiveConversionAfterZenzStop(
      mozc::commands::Command* command,
      absl::string_view debug);
  ZenzLiveCorrector* EnsureZenzLiveCorrector();
  // After a commit: turns down Zenz's changes when the user committed Mozc's
  // text that Space brought back, and takes a turn-down back when the user
  // committed Zenz's text that was not shown because of it.
  void UpdateZenzRejections(const mozc::commands::Command& command);
  // Undo of a commit takes back what it did to the turned-down changes.
  void UndoZenzRejections();
  // Keeps the selected segments for UpdateZenzRejections() before a commit
  // from the conversion.
  void KeepZenzCommitSegments();
  // Keeps the changes waiting for a commit before a partial commit with its
  // Undo entry (just pushed), so that its Undo puts them back with the whole
  // conversion.
  void KeepZenzTurnDownBeforePartialCommit();
  // Whether the scorer is known not to answer checks. Asked again once it
  // is seen to be replaced.
  bool IsZenzVerifyUnsupported();
  // Shows Zenz's fix `zenz_value` of the live text, which passed
  // CheckZenzFix(); `reading_correction_offsets` from it.
  bool ShowZenzLiveFix(std::string zenz_value,
                       std::vector<size_t> reading_correction_offsets,
                       mozc::commands::Command* command);
  // What a fix of Zenz's must pass before it is shown, with live conversion
  // and with Space alike: it keeps the user's words and the typing
  // corrections shown, makes no CANDIDATE_ONLY English automatic, and passes
  // the privacy checks.  Returns the reason it fails, or nullopt; fills
  // `reading_correction_offsets` with where the typing corrections are in
  // `fixed`.
  std::optional<std::string> CheckZenzFix(
      absl::string_view fixed,
      std::vector<size_t>* reading_correction_offsets) const;
  // Space with live conversion off, and reconversion: checks Mozc's
  // conversion with Zenz before showing it. Returns false when Zenz is not
  // used for it.
  // Lets a command sequence waiting for the reconversion go on.
  bool LeaveTheSelectionOnFailedReconversion(commands::Command* command);
  ImeContext::State state_before_reconversion_ = ImeContext::PRECOMPOSITION;
  void ResumeCommandSequenceAfterReconversion(
      mozc::commands::Command* command) const;
  // Convert(), with the candidate list open from the first conversion when
  // `open_list` (Space on a chosen prediction).
  bool ConvertComposition(mozc::commands::Command* command, bool open_list);
  // Forgets typed_before_chosen_prediction_ once the conversion that Space
  // on a chosen prediction started is no longer shown.
  void ForgetTypedBeforeChosenPredictionIfLeft();
  bool MaybeStartZenzVerifyOnSpace(
      mozc::commands::Command* command,
      const engine::ConversionPreferences& preferences,
      bool show_candidate_window, bool reconversion = false);
  // Shows the conversion Space asked for: along `prefix` (Zenz's fix) when it
  // is not empty, otherwise Mozc's.
  // `reason` says how the check ended, in the output's Zenz debug text.
  bool FinishZenzVerifyOnSpace(mozc::commands::Command* command,
                               const std::string& prefix,
                               absl::string_view reason);
  // Runs the check and fix of pending_zenz_live_ until it needs Zenz (then
  // asks and waits) or ends (then shows the result).
  bool AdvanceZenzVerifyCorrection(mozc::commands::Command* command,
                                   bool refresh_output_on_submit);
  // The preferences live conversion converts with.
  engine::ConversionPreferences LiveConversionPreferences() const;
  bool OutputZenzLiveCorrection(
      absl::string_view value,
      mozc::commands::Command* command);
  bool RevertZenzLiveCorrectionToNormalConversion(
      mozc::commands::Command* command);
  // Keeps the changes Ctrl+Delete put back, for the rest of the composition.
  void NoteZenzRevertedChanges(
      const std::vector<engine::ZenzPlacedChange>& changes);
  // The text of the conversion on screen, its selected candidates.
  std::string SelectedConversionText() const;
  // Space's conversion shows Zenz's fix as it was made: no list is open and
  // nothing in it was changed.
  bool IsZenzSpaceFixShown() const;
  // Ctrl+Delete on it: Mozc's conversion instead, whose commit turns the fix
  // down.
  bool RevertZenzSpaceFix(mozc::commands::Command* command);
  // Ctrl+Delete (RevertZenzToMozc) on whichever fix is shown.
  bool RevertShownZenzFix(mozc::commands::Command* command);
  bool CommitZenzLiveCorrectionResult(mozc::commands::Command* command);

  bool SetPendingDirectCommitLearning(
      absl::string_view key,
      absl::string_view value,
      absl::string_view reason);
  bool SetPendingDirectCommitLearningFromCommittedResult(
      const mozc::commands::Command& command,
      absl::string_view reason);
  void ConfirmPendingDirectCommitLearning(absl::string_view reason);
  void DiscardPendingDirectCommitLearning(
      absl::string_view reason, bool force_rollback = false);
  void HandlePendingDirectCommitLearningForKeyEvent(
      const mozc::commands::KeyEvent& key);
  void HandlePendingDirectCommitLearningForSessionCommand(
      mozc::commands::SessionCommand::CommandType type);

  bool HasVisibleZenzLiveCorrection() const;
  void CancelPendingZenzLiveCorrection();
  void ClearZenzLiveCorrectionState();

  // Fill command's output according to the current state.
  void OutputFromState(mozc::commands::Command* command);
  void Output(mozc::commands::Command* command);
  void MaybeUpdateCandidateActionFooter(mozc::commands::Output* output) const;
  void OutputMode(mozc::commands::Command* command) const;
  void OutputComposition(mozc::commands::Command* command) const;
  void OutputKey(mozc::commands::Command* command) const;

  bool ExecuteCommandSequence(
      const mozc::keymap::CommandSequence& command_sequence,
      mozc::commands::Command* command);

  bool ExecuteCommandSequenceWithInitialOutput(
      const mozc::keymap::CommandSequence& command_sequence,
      const mozc::commands::Output* initial_output,
      mozc::commands::Command* command);

  bool ExecuteDirectInputCommand(
      mozc::keymap::DirectInputState::Commands key_command,
      mozc::commands::Command* command);

  // An IME ON key can restore hiragana from temporary Shift ASCII without
  // committing composition. Keep other already-on input modes unchanged.
  bool IMEOnWhenAlreadyOn(mozc::commands::Command* command);

  bool ExecutePrecompositionCommand(
      mozc::keymap::PrecompositionState::Commands key_command,
      mozc::commands::Command* command);

  bool ExecuteCompositionCommand(
      mozc::keymap::CompositionState::Commands key_command,
      mozc::commands::Command* command);

  bool ExecuteConversionCommand(
      mozc::keymap::ConversionState::Commands key_command,
      mozc::commands::Command* command);

  bool ExecuteCommandName(const std::string& command_name,
                          mozc::commands::Command* command);

  // SendKey, or the Kana key pressed twice (TOGGLE_HIRAGANA_KATAKANA) with
  // toggle_hiragana_katakana: the path of the key bound to DisplayAsHiragana
  // or DisplayAsFullKatakana, whatever the keys are bound to.
  bool SendKeyInternal(commands::Command* command,
                       bool toggle_hiragana_katakana);
  bool SendKeyDirectInputState(const commands::KeyEvent& binding_key,
                               commands::Command* command);
  bool SendKeyPrecompositionState(const commands::KeyEvent& binding_key,
                                  commands::Command* command);
  bool SendKeyCompositionState(const commands::KeyEvent& binding_key,
                               commands::Command* command,
                               bool toggle_hiragana_katakana);
  bool SendKeyConversionState(const commands::KeyEvent& binding_key,
                              commands::Command* command,
                              bool toggle_hiragana_katakana);
  // A key that edits the composition, or moves its cursor.
  static bool EditsComposition(keymap::CompositionState::Commands key_command);
  // Backspace on a conversion that kind_changed_while_typing_ marks.
  bool BackspaceAfterKindChangedWhileTyping(commands::Command* command);
  // The Kana key pressed twice on a prediction chosen (Tab): the reading
  // of the prediction becomes the composition, shown in the other kana.
  // False when there is no prediction to turn.
  bool ToggleKindOfChosenPrediction(commands::Command* command);
  // A command to the next or the previous candidate: ConvertNext, ConvertPrev,
  // and PredictAndConvert on a key that does not predict while composing
  // (↓ in a conversion in some key maps; not Tab).
  static bool IsNextOrPrevCandidate(
      const keymap::KeyMapManager& keymap,
      const commands::KeyEvent& binding_key,
      keymap::ConversionState::Commands key_command);
  // The key goes to the next or the previous candidate in a conversion.
  static bool MovesToAnotherCandidate(const keymap::KeyMapManager& keymap,
                                      const commands::KeyEvent& binding_key);
  // The command of the Kana key pressed twice, for the target shown now (the
  // segment chosen; while composing, the whole text): DisplayAsFullKatakana
  // when it is hiragana, DisplayAsHiragana otherwise.
  std::string HiraganaKatakanaToggleCommand() const;

  bool MoveCursorToEndInternal(mozc::commands::Command* command,
                               bool clear_undo);

  // update last_command_time;
  void UpdateTime();

  // update preferences only affecting this session.
  void UpdatePreferences(mozc::commands::Command* command);

  // Modify input of SendKey, TestSendKey, and SendCommand.
  void TransformInput(commands::Input* input, commands::KeyEvent* numpad_key = nullptr);

  // ensure session status is not DIRECT.
  // if session status is DIRECT, set the status to PRECOMPOSITION.
  void EnsureIMEIsOn();

  // return true if |key_event| is a triggering key_event of
  // AutoIMEConversion.
  bool CanStartAutoConversion(const mozc::commands::KeyEvent& key_event) const;

  // return true if the current composition should be committed directly
  // after typing the configured punctuation/symbol key.
  bool CanDirectCommitAfterPunctuation(
      const mozc::commands::KeyEvent& key_event) const;

  // Handles KeyEvent::activated to support indirect IME on/off.
  bool HandleIndirectImeOnOff(mozc::commands::Command* command);

  // Commits the raw text of the composition.
  bool CommitRawText(commands::Command* command);
};

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_SESSION_H_
