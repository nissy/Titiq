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

#include <chrono>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "absl/container/flat_hash_set.h"
#include "absl/functional/function_ref.h"
#include "absl/strings/string_view.h"
#include "absl/time/time.h"
#include "base/conversion_revision.h"
#include "composer/composer.h"
#include "composer/table.h"
#include "converter/reading_search.h"
#include "engine/engine_interface.h"
#include "engine/retry_segment.h"
#include "engine/zenz_rejection_store.h"
#include "protocol/commands.pb.h"
#include "protocol/config.pb.h"
#include "session/ime_context.h"
#include "session/keymap.h"
#include "session/live_conversion_presentation.h"
#include "session/retry_conversion.h"
#include "session/zenz_context_assembler.h"
#include "session/zenz_live_corrector.h"
#include "session/zenz_prompt_builder.h"
#include "session/zenz_reading_correction.h"
#include "session/zenz_verify_fixer.h"
#include "transliteration/transliteration.h"
#include "zenz/zenz_token_info.h"

namespace mozc {
namespace session {

class Session {
 public:
  explicit Session(const EngineInterface& engine);
  ~Session();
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
      mozc::commands::Command& command);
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
  bool PredictAndConvert(mozc::commands::Command* command,
                         bool keep_live_on_failure = false);
  // Note: Commit() also triggers zero query suggestion.
  // TODO(team): Rename this method to CommitWithZeroQuerySuggest.
  bool Commit(mozc::commands::Command* command);
  bool CommitNotTriggeringZeroQuerySuggest(commands::Command* command);
  bool CommitFirstSuggestion(mozc::commands::Command* command);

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
  // Drop rows retained by this edit and snapshots that Undo can restore.
  void InvalidatePredictions();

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

    bool Matches(const ImeContext& input) const;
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

  // True while typing, false once the user works on the conversion itself
  // (choosing a candidate, moving among segments, changing the script).
  bool live_conversion_active_ = false;

  // The IDs in a visible suggestion list belong to its own converter.
  // Keep them together across pending romaji and asynchronous redraws.
  PassiveSuggestionSnapshot live_suggestion_;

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
  using StablePresentationSpan = live_conversion::StableSpan;
  using PendingLiveConversionPresentation = live_conversion::Presentation;
  std::optional<PendingLiveConversionPresentation>
      pending_live_conversion_presentation_;

  // The screen includes an unfinished suffix. Only whole visible segments
  // may be carried into the next edit, whether checking or after deletion.
  struct HeldLiveConversionDisplay {
    commands::Preedit preedit;
    absl::Time since;
    std::optional<PendingLiveConversionPresentation> prefix;
    // Navigation after deletion can start a check for this reading. The
    // permission belongs to the edit that made it, not the navigation key.
    bool allow_check = true;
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
  // Space or an arrow made Zenz's fix of the live text the conversion the user
  // works on. Only for the retry key, which shows the text before the fix
  // first: Ctrl+Delete acts there as on any conversion.
  struct ZenzFixTaken {
    std::string shown;
    std::vector<engine::ZenzPlacedChange> changes;
    engine::ConversionPreferences preferences;
    bool protected_input = false;
  };
  std::optional<ZenzFixTaken> zenz_fix_taken_;
  // It ends with the conversion, when another text is shown, when the
  // correction is turned off and when the protection of the input changes.
  void EndZenzFixTakenIfOver();
  // The changes Ctrl+Delete put back in this composition: Zenz does not make
  // them again while it is typed on.
  std::vector<engine::ZenzChange> zenz_reverted_changes_;
  // Zenz's changes the retry key put aside, while a text without them is
  // shown. Typing on or committing a part keeps them away for the rest of the
  // composition (zenz_reverted_changes_); nothing is turned down for good.
  std::vector<engine::ZenzPlacedChange> zenz_fix_put_aside_;
  // The operation being handled came while Zenz's check went on, before its
  // fix was seen (IsZenzFixUnseen() when it came).
  bool zenz_key_fix_unseen_ = false;
  // Fixes (`value`, Zenz's text) not made because they were turned down.
  std::vector<ZenzRejectionCandidate> zenz_rejection_withheld_;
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

  struct CapturedConversion {
    uint64_t revision;
    int64_t second;
    std::string context;
    engine::ConversionForCheck conversion;
    // Empty for the initial live callback, otherwise the applied suggestion.
    std::string prefix = {};
  };
  enum class LookupPurpose { kSuggestion, kFocus };
  struct PreparedLookup {
    LookupPurpose purpose;
    std::string baseline;
    CapturedConversion path;
  };
  struct PendingZenzLiveCorrection {
    // The initial callback consumes the shown conversion. Later, only the
    // protected-word check may reuse a suggestion from this same request.
    // ConversionRequestOnly deliberately drops both.
    std::optional<CapturedConversion> captured;
    // Only the next proposal in this verification may use this lookup.
    // Never replace the captured path of the sentence still being scored.
    std::optional<PreparedLookup> prepared_lookup;
    // Covers all scoring rounds, including a change of focus source.
    DictionarySnapshot dictionary;
    ZenzBranch branch;
    uint32_t generation = 0;
    std::string key;
    bool contextual_word = false;
    bool complete_compound_context = false;
    // Positions refer only to the initial verification's dictionary list.
    uint8_t homophone_index = 0;
    uint8_t homophone_lower_mask = 0;
    // From before the first dictionary lookup, including a reused live path.
    std::optional<uint64_t> homophone_revision;
    std::vector<std::string> homophones;
    std::string context_class;
    bool has_prompt_context = false;
    // An empty history is sufficient for the original first-kana and
    // two-segment reviews. Prefixed stems and standalone predicates
    // require both preceding-text fields to be explicitly empty.
    enum class Standalone {
      kNone,
      kInferred,
      kReported,
      kReportedPlainSource,
    };
    Standalone standalone = Standalone::kNone;
    bool HasEmptyLeftContext() const { return standalone != Standalone::kNone; }
    bool HasReportedEmptyContext() const {
      return standalone == Standalone::kReported ||
             standalone == Standalone::kReportedPlainSource;
    }
    std::string mozc_value;
    std::string symbol_style_source;
    std::string prompt;
    // Typing/spelling corrections visible in the Mozc baseline. The prompt
    // uses their corrected reading, and the result must keep their surfaces.
    std::vector<ReadingCorrectionSpan> reading_corrections;
    // The optional review budget starts at scheduling. A delayed live
    // callback resets issued_at for normal verification only.
    absl::Time scheduled_at;
    absl::Time issued_at;
    uint32_t poll_count = 0;
    bool keep_kanji_words = false;
    // A scheduled live check has no fixer until its first callback.
    // Space and reconversion start with a fixer. If the privacy mode
    // changes, they keep the conversion request and drop its verification.
    std::optional<ZenzVerifyFixer> verify_fixer;
    // The preferences of the conversion checked.
    engine::ConversionPreferences preferences;
    // Every protected range requires rechecking the fix. Only a word with
    // a known reading offset can also be checked for displacement.
    std::vector<std::pair<std::optional<size_t>, std::string>> user_word_places;
    // Started by Space with live conversion off: the composition stays until
    // the check ends, then the conversion (fixed or Mozc's) is shown.
    bool space = false;
    bool space_show_candidate_window = false;
    // Only the retry key waits for its first text. The round must not
    // inherit a response from before a change in protection.
    std::optional<bool> retry_protection;
    // The initial lookup runs synchronously and leaves the selection in
    // place on failure. Later checks can still be editing the same selection.
    bool initial_reconversion = false;
    // The segments of each sentence the check went through, Mozc's first:
    // a fix's changes are between them.
    std::vector<std::pair<std::string, std::vector<engine::ZenzSegment>>>
        sentence_segments;
    // Fixes not made because the user turned them down.
    std::vector<ZenzRejectionCandidate> withheld;

    using Snapshot = std::shared_ptr<const engine::CheckedSegmentPlan>;
    std::vector<std::vector<converter::Candidate>> checked;
    // Filtered alternatives for the original short path with fixed names.
    ZenzVerifyFixer::Groups named_groups;
    Snapshot replay;
    // Speculative conversion for one alternative on a checked path. Never
    // shared across requests or used to decide which alternative wins.
    struct PreparedReplay {
      size_t source;
      std::string baseline;
      Snapshot plan;
      engine::ConversionForCheck conversion;
    };
    std::optional<PreparedReplay> prepared_replay;
    // A forcing operation closes live scoring even if a later verification
    // reply advertises the model while that operation settles the check.
    // A live check may spend its one comparison on either model.
    enum class Rerank { kUnavailable, kReady, kSubmitted, kClosed };
    bool Comparing() const;
    void RecordComparison() {
      if (!space) rerank = Rerank::kSubmitted;
    }
    Rerank rerank = Rerank::kUnavailable;
    void SaveChoices(engine::ConversionForCheck&& conversion);
    void BeginVerification(engine::ConversionForCheck&& conversion);
    bool WouldRomanizeJapanese(const engine::ConversionForCheck& fix) const;
    // Space's or a reconversion's check when the privacy mode changes: only
    // its conversion request stays. Its prompt (which may hold the text
    // before the cursor), the sentences it went through and anything added
    // later go: what stays is named here.
    PendingZenzLiveCorrection ConversionRequestOnly() const;
    uint32_t WaitMsec() const;
    absl::Time Deadline() const;
    absl::Time ReviewDeadline() const;
    void AttachCallback(commands::Command* command, uint32_t delay_msec) const;
  };

  uint32_t zenz_live_generation_ = 0;
  // The scorer said it does not answer checks.  Held until the client sees
  // that scorer replaced (ZenzClient::RefusesVerify()).
  bool zenz_verify_unsupported_ = false;
  // The client said the input is a password's: the Mac does under Secure
  // Event Input.  Taken from the last command that sent a context.
  bool zenz_password_input_ = false;
  // The last declaration from the input field. The current composition's
  // stricter setting, if any, lives in its existing client context.
  bool private_input_field_ = false;
  // Set only for the current key/command, before SUBMIT suppresses
  // prediction history. A commit can finish or replace its ImeContext.
  bool input_blocks_persistence_ = false;
  // Only field protection transfers to the client snapshot. The origin of
  // incognito text stays on the edit, independent of explicit pin actions.
  bool input_protects_field_ = false;
  // The privacy mode under which the previous input's results were made.
  bool last_input_incognito_ = false;
  struct LiveText {
    std::string reading;
    std::string value;
    // While holding a display, the suffix is still the raw input.
    bool held = false;
    std::string WithPunctuation(const composer::Composer& before,
                                const composer::Composer& after,
                                bool reading_unchanged) const;
  };
  // Settings, password fields and the end of a deletion can change the
  // conversion without redrawing the client. Keep its text for a commit
  // until the reading changes or the client receives a preedit or result.
  std::optional<LiveText> live_text_until_redraw_;

  // Whether a fix's conversion may be taken: not if it makes a change the
  // user turned down (that is kept for the commit to decide on). Keeps its
  // segments when it may.
  bool TakeZenzFixUnlessTurnedDown(absl::string_view sentence,
                                   const engine::ConversionForCheck& converted,
                                   PendingZenzLiveCorrection* pending) const;

  // The fix shown by live conversion, as it was taken: all it needs to be
  // drawn, written, turned down or kept. Taking a fix moves what it needs
  // here and drops the check (its prompt may hold the text before the
  // cursor), so that nothing of the check outlives it (#338).
  struct ZenzLiveShown {
    // Space or ↓ kept the fix shown because Mozc could not write it: the
    // next Space or ↓ on it opens Mozc's list instead.
    bool kept_by_convert_next = false;
    PendingZenzLiveCorrection::Snapshot replay;
    std::string key;
    std::string display_key;
    std::string value;
    // Mozc's text (the check's) and Zenz's changes to it: what Ctrl+Delete
    // brings back and turns down.
    ZenzRejectionCandidate mozc;
    // Corrections kept by the fix, and their byte offsets in value.
    std::vector<ReadingCorrectionSpan> reading_corrections;
    std::vector<size_t> reading_correction_offsets;
    // Reading/value spans that were proven by an earlier Mozc presentation
    // and are still valid for the fix shown.  Unlike the latest Mozc
    // segmentation, these spans are intentionally persistent: a later
    // conversion may merge or split segments without invalidating an
    // unchanged leading reading/value correspondence.
    std::vector<StablePresentationSpan> stable_spans;
  };
  // Live correction: a check runs, or the fix it took is shown, or neither;
  // never both (#354). Taking a fix ends its check, and an edit ends the fix
  // before the next check starts (PrepareReadingEdit()).
  std::variant<std::monostate, PendingZenzLiveCorrection, ZenzLiveShown>
      zenz_live_;
  // The check running, if any (live, Space's or a reconversion's).
  PendingZenzLiveCorrection* ZenzCheck() {
    return std::get_if<PendingZenzLiveCorrection>(&zenz_live_);
  }
  const PendingZenzLiveCorrection* ZenzCheck() const {
    return std::get_if<PendingZenzLiveCorrection>(&zenz_live_);
  }
  // Space's check: live conversion off, or a reconversion.
  bool ZenzSpaceChecking() const {
    const PendingZenzLiveCorrection* const check = ZenzCheck();
    return check != nullptr && check->space;
  }

  // One round of the retry key (defined with what it keeps, below).
  struct RetryRound;
  std::unique_ptr<RetryRound> retry_round_;

  bool RetryConversion(commands::Command* command);
  bool RetrySelection(commands::Command* command);
  void BeginRetryDisplay();
  void HideRetryCandidates();
  void StyleRetryOutput(commands::Output* output) const;
  bool ShowNextRetry(commands::Command* command);
  bool OutputRetryOriginal(commands::Command* command);
  void ReplaceContextForRetry(const ImeContext& context);
  std::string RetryReading() const;
  std::string RetryScreen() const;
  void DiscardRetry();
  void EndRetryRoundIfChanged();
  // Letters at the end are closed only while they are shown as corrected.
  void ReopenInputWithoutCorrection();
  // After several rounds in a row whose scores came too late, the retry key
  // does not ask for them for a while. Only that, a round with its scores and
  // turning the correction on or off change it.
  struct RetryScorePause {
    int late_rounds = 0;
    // Not of the wall clock, which can be set back.
    std::chrono::steady_clock::time_point until;
  };
  RetryScorePause retry_score_pause_;
  // The same for other readings and particles, where a round took all the time
  // and had none to show: they are not begun for a while.
  RetryScorePause retry_reading_pause_;
  // They are waited for this much longer, once the ones of the reading typed
  // are known. Too late, none of them is shown. Longer in tests, which are not
  // optimized.
  absl::Duration retry_reading_wait_ = absl::Milliseconds(50);
  // The time of the key's limits, which is not set back or forward. Another
  // one in tests.
  std::function<absl::Time()> retry_clock_ = [] {
    return absl::UnixEpoch() +
           absl::FromChrono(
               std::chrono::steady_clock::now().time_since_epoch());
  };

  ZenzContextAssembler zenz_context_assembler_;
  std::unique_ptr<ZenzLiveCorrector> zenz_live_corrector_;

  struct UndoEntry {
    uint64_t id = 0;
    std::unique_ptr<ImeContext> context;
    // Only the stores that produced a reversible record for this commit.
    uint64_t learning_id = 0;
    // What waited for the commit, for a partial commit; nothing otherwise.
    std::optional<ZenzTurnDownCandidates> zenz_turn_down;
    engine::ZenzRejectionStore::UndoReceipt zenz_rejection_decisions;
  };

  // Undo stack. *begin is the oldest, and *back is the newest.
  std::deque<UndoEntry> undo_contexts_;
  // Only a commit made by this operation can identify itself to the client
  // and record the corrections it turned down.
  bool undo_entry_pushed_ = false;
  // The learning of the last commit that no text Undo entry holds: moved
  // from the entry once typing took its text Undo (b8690065), or a direct
  // commit (punctuation, a live choice) that has no entry. Its rules are the
  // entry's: Revert and the explicit cancel resolve it; it ends (is kept)
  // with text Undo and is replaced by the next commit (#330). Never copied.
  uint64_t learning_outside_undo_ = 0;
  // The client's context revision last seen (Context.revision). The client
  // changes it when the caret may have left what Titiq committed: a key or a
  // click that goes to the application, a tool's text (#328). Session's text
  // Undo and learning revert end there, as the client's own Undo does.
  std::optional<int32_t> client_revision_;
  std::optional<int32_t> delegated_backspace_revision_;

  std::unique_ptr<ImeContext> CreateContext(
      const EngineInterface& engine) const;

  void PushUndoContext(std::unique_ptr<ImeContext> before,
                       uint64_t learning_id = 0);
  // Back to editing `reading`, the one shown or committed. The choices made
  // in the live conversion apply again. Nothing changes outside a conversion.
  static void ReturnToReading(absl::string_view reading, ImeContext* context);
  bool RestoreUndoneEdit(commands::Command* command);
  bool PrepareUndo(mozc::commands::Command* command) const;
  std::optional<commands::DeletionRange> UndoRange(
      const commands::Input& input) const;
  void PopUndoContext();
  enum class LearningDisposition {
    kKeep,
    kUndoText,
    kUndoAllText,
    kCancelLearning
  };
  void ResolveLearning(uint64_t& learning_id, LearningDisposition disposition);
  // The learning of the last commit: the newest Undo entry's, or the one
  // outside text Undo (moved out by typing, or of a direct commit).
  uint64_t& LastCommitLearning();
  // ClearUndoContext for an edit of the composition: keeps the learning.
  void ClearUndoForCompositionEdit();
  // Makes `learning_id` the last commit's learning outside text Undo,
  // ending the one before. A learning typed under protection is ended.
  void HoldLearningOutsideUndo(uint64_t learning_id);
  // Clear the undo context.
  // This should be called when the composer's preedit or cursor position
  // is updated by non-undo related operations. This achieves intuitive
  // behavior, which clears the undo context on the user's edit operation.
  void ClearUndoContext();
  bool HasUndoContext() const;
  // Whether the command comes from another client revision than the last.
  bool ClientRevisionChanged(const commands::Command& command) const;
  // Ends text Undo and learning revert on a changed revision, and records it.
  // Only for a command that acts: a probe (TEST_SEND_KEY, PREPARE_UNDO,
  // GET_STATUS) asks ClientRevisionChanged and changes nothing.
  void FollowClientRevision(const commands::Command& command);

  // Set command.output.status.undo_available to true if HasUndoContext()==true.
  // Otherwise no-op.
  // Some code treats empty Status and default Status differently so
  // we don't want to create a new Status instance if not required.
  void MaybeSetUndoStatus(commands::Command* command,
                          const UndoEntry* committed) const;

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
  // The learning of the reranked preedit when it was committed, if it was.
  std::optional<uint64_t>
  CommitPendingRerankedPreeditAfterConvertCancelForDirectCommit(
      const composer::Composer& composer, const commands::Context& context);

  bool ConvertToTransliteration(
      mozc::commands::Command* command,
      mozc::transliteration::TransliterationType type);

  // Validate a visible conversion candidate before persisting a user pin.
  bool UpdatePinnedCandidate(mozc::commands::Command* command, bool pin);

  enum class CommitScope { kAll, kPrefix, kDirect };
  bool FinishCommit(commands::Command* command, CommitScope scope,
                    bool trigger_zero_query_suggest);
  bool CommitBeforeTurningOff(commands::Command* command);
  bool CommitSegmentPrefix(commands::Command* command, bool through_focus,
                           std::unique_ptr<ImeContext> before);

  // Commits without EngineConverter.
  void CommitCompositionDirectly(commands::Command* command);
  bool InsertAndCommitDirectly(commands::Command* command);
  void CommitReadingWithPunctuation(const composer::Composer& before,
                                    uint64_t preceding_learning_id,
                                    commands::Command* command);
  void CommitSourceTextDirectly(commands::Command* command);
  void CommitRawTextDirectly(commands::Command* command);
  // What Undo restores after a commit without EngineConverter.
  enum class DirectCommitUndo {
    kNone,     // Nothing: the commit ends the Undo entries before it.
    kReading,  // The reading (ReturnToReading), with no learning to revert.
  };
  // The Undo entry, the commit and the result that Undo measures belong
  // together: a caller only chooses which Undo.
  void CommitStringDirectly(absl::string_view key, absl::string_view preedit,
                            commands::Command* command,
                            DirectCommitUndo undo = DirectCommitUndo::kNone);
  // CommitStringDirectly for a commit with no text Undo that learned: holds
  // `learning_id` outside text Undo once the commit has ended the record
  // before. Nothing committed keeps it.
  void CommitDirectlyHoldingLearning(absl::string_view key,
                                     absl::string_view preedit,
                                     uint64_t learning_id,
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

  ImeContext* LiveSuggestionForAction();
  bool HasUsableLiveSuggestion() const;

  // Select, highlight and submit share the same row ownership and rejection.
  enum class CandidateCommandOutcome { kIgnored, kApplied, kSelectedOnly };
  CandidateCommandOutcome ExecuteCandidateCommand(commands::Command* command);
  ImeContext* ResolveCandidateOwner(const commands::SessionCommand& action);
  void OutputUnappliedAction(commands::Command* command) const;
  void AcceptCandidateSelection(commands::Command* command);
  bool SubmitSuggestion(commands::Command* command, ImeContext* owner,
                        std::optional<int> row_id,
                        std::unique_ptr<ImeContext> before = nullptr);

  // The composer edits the reading between these two steps. A deletion
  // keeps the surviving words without scheduling another correction.
  enum class ReadingEdit { kInsert, kDelete };
  void PrepareReadingEdit(ReadingEdit edit);
  void OutputEditedReading(commands::Command* command, ReadingEdit edit,
                           PassiveSuggestionSnapshot* held_suggestion = nullptr);
  bool MaybeStartLiveConversion(
      commands::Command* command, ReadingEdit edit = ReadingEdit::kInsert,
      PassiveSuggestionSnapshot* held_suggestion = nullptr);
  // When Zenz checks the new text, the display on the screen stays until the
  // check ends: the converted words before it and the kana typed since.
  bool StartLiveConversion(mozc::commands::Command* command,
                           const std::string& live_conversion_key,
                           PassiveSuggestionSnapshot* held_suggestion,
                           bool deleting);
  bool ConvertLiveReading(commands::Command* command,
                          const std::string& live_conversion_key,
                          const std::string& live_conversion_preedit,
                          std::optional<CapturedConversion>* capture = nullptr,
                          bool rank_immediate_live = false);
  // Makes the converter's conversion the live text.
  void ShowConversionAsLiveText(commands::Command* command,
                                const std::string& live_conversion_key,
                                const std::string& live_conversion_preedit);
  void RefreshPendingConversionForPrivacy();
  // After deletion or cancellation of an obsolete check, edit and commit
  // the held display. Navigation can start a fresh check on the new ranking.
  void ReleaseUncheckedLiveDisplay(bool check);
  void ClearLiveConversionText();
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
  //   SendCommand: CommandPolicy::For()
  //   SendKey with Space's check (live conversion off): every key, since
  //     every key acts on Space's conversion
  //   SendKeyConversionState (live conversion on): GetLiveTextUse()
  // The wait is at most the check's own limit (Space's 80 ms, the held
  // display's 300 ms); then what Zenz answered is shown, or Mozc's text.
  // `shown`, when given, gets the output of the check's end (what is shown
  // then); otherwise it is dropped, for the operation's own output.
  // An operation can wait less: until `latest` (real time).
  void SettleZenzCheck(commands::Command* shown = nullptr,
                       absl::Time latest = absl::InfiniteFuture());
  // When SettleZenzCheck() dropped the check's end and the operation gave no
  // text, gives the check's end (what is shown now).
  void OutputSettledZenzCheckIfNone(commands::Command* command);
  // While the live text is checked, gives what is shown (the held display,
  // the fix, or the live text), not the converter's text.
  void OutputShownWhileZenzChecks(commands::Command* command);
  // Makes the converter hold Zenz's visible fix, so that moving among the
  // segments and candidates works on the checked text.  False when Mozc
  // cannot write the fix (then Mozc's live text, which Zenz checked).
  bool PromoteVisibleZenzFixToConversion();
  // The same on `context`.
  bool WriteZenzFix(const ZenzLiveShown& fix, ImeContext* context) const;
  // Opens the list with the text shown chosen: live conversion becomes an
  // ordinary conversion of it (Zenz's fix kept when Mozc can write it).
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
  LiveText ShownLiveConversionText() const;
  void RememberLiveTextUntilRedraw(LiveText shown);
  bool HasLiveTextUntilRedraw() const;
  std::optional<LiveText> TakeLiveTextUntilRedraw();
  void UpdateLiveTextAfterOutput(const commands::Output& output);
  // Private input may read existing corrections; incognito may not.
  bool CanReadZenzMemory() const;
  bool CanPersistPersonalization() const;
  // When the undo of learning that waits in this field may be finished, if the
  // field ends now.
  LearningEnd FieldLearningEnd() const;
  // Waits for the running check's answer until `wait_end`; true when it is
  // there.
  bool WaitForZenzCheckAnswer(absl::Time wait_end);
  // Outputs again what is shown now (the live conversion, a Zenz fix, or the
  // composition), consuming the command.
  bool OutputShownLiveConversion(mozc::commands::Command* command) const;
  void ClearLiveConversionState();
  void InsertKeyAndClearUndo(const commands::KeyEvent& key);
  bool InsertReadingCharacter(commands::Command* command);
  enum class DeleteDirection { kForward, kBackward };
  bool DeleteReadingCharacter(commands::Command* command,
                              DeleteDirection direction);
  // Starts prediction candidate selection from a live-conversion-backed
  // CONVERSION state.  Other conversion keys keep following their existing
  // keymap-defined conversion path, while Tab-style prediction keys focus
  // prediction candidates.
  // With live conversion, the prediction list is one segment; → and ← leave
  // it for the ordinary conversion of the same reading, segment by segment.
  bool LeavePredictionForSegments(mozc::commands::Command* command,
                                  bool focus_last);
  // nullopt refreshes predictions. An empty snapshot keeps the list hidden.
  std::optional<PassiveSuggestionSnapshot> SuggestionsToHoldForKey(
      const commands::KeyEvent& key) const;
  bool AttachPassiveSuggestionSnapshot(
      const mozc::commands::Input& input,
      PassiveSuggestionSnapshot* snapshot,
      mozc::commands::Output* output);
  // Focus the actual displayed passive-suggestion list, held or freshly made.
  bool FocusDisplayedPassiveSuggestion(mozc::commands::Command* command);
  bool AttachLiveConversionSuggestionCandidateWindow(
      const mozc::commands::Input& input,
      mozc::commands::Output* output);
  void FillLiveDisplay(mozc::commands::Output* output) const;
  void FillCurrentEdit(commands::Command* command) const;
  bool CopyCachedLiveSuggestion(mozc::commands::Output* output) const;
  bool MaybeCommitLivePunctuation(commands::Command* command);
  live_conversion::ConversionView LiveConversionBaseline() const;
  bool OutputPendingLiveConversion(
      mozc::commands::Command* command,
      PendingLiveConversionPresentation* stable_presentation = nullptr) const;
  std::vector<StablePresentationSpan> BuildStablePresentationSpans(
      absl::string_view visible_value) const;
  std::vector<StablePresentationSpan> MergeStablePresentationSpans(
      absl::string_view visible_value,
      const std::vector<StablePresentationSpan>& previous_spans) const;
  std::optional<PendingLiveConversionPresentation>
  CapturePendingLiveConversionPresentationForContinuedInput() const;
  // The same for Backspace and Delete, also when Mozc's own text is shown.
  std::optional<PendingLiveConversionPresentation>
  CaptureShownLiveConversionPresentationForEditing() const;

  // zenz live correction.
  bool MaybeScheduleZenzLiveCorrection(mozc::commands::Command* command);
  bool ResumeCommandSequence(mozc::commands::Command* command);
  // Whether Zenz may be asked about this reading, for every caller: the
  // setting, the field, the input mode, the scorer and what the reading holds.
  struct ZenzRefusal {
    bool refused = false;
    // For the checker, where it is told.
    std::string reason;
  };
  ZenzRefusal RefuseZenz(absl::string_view key);
  // The prompt of a check, with the text before the cursor it may use.
  std::string ZenzPrompt(absl::string_view corrected_key,
                         ZenzAssembledContext* before,
                         bool* empty_left_context = nullptr) const;
  void BeginZenzCheck(PendingZenzLiveCorrection pending,
                      absl::string_view corrected_key,
                      engine::ConversionForCheck* space_conversion);
  bool OutputPendingZenzCheck(commands::Command* command) const;
  bool ApplyZenzLiveCorrection(mozc::commands::Command* command);
  void InvalidateShownConversion();
  bool HasPlainConversionInput() const;
  bool CanReuseConversion() const;
  bool MatchesConversion(const CapturedConversion& capture,
                         const PendingZenzLiveCorrection& pending) const;
  const engine::ConversionForCheck* ReusableSuggestion(
      const PendingZenzLiveCorrection& pending) const;
  bool MatchesShownConversion(const CapturedConversion& shown,
                              const PendingZenzLiveCorrection& pending) const;
  bool AdvancePendingZenzLiveCorrection(commands::Command* command,
                                        bool live_callback = false);
  std::optional<absl::Time> HeldZenzCheckDeadline() const;
  absl::Time CurrentZenzCheckDeadline() const;
  absl::string_view ExpiredZenzCheckReason(absl::Time now) const;
  bool IsCurrentZenzLiveCorrectionCallback(
      const mozc::commands::Command& command) const;
  bool FinishZenzCheckWithoutFix(commands::Command* command,
                                absl::string_view reason);
  ZenzLiveCorrector* EnsureZenzLiveCorrector();
  // After a commit: turns down Zenz's changes when the user committed Mozc's
  // text that Space brought back, and takes a turn-down back when the user
  // committed Zenz's text that was not shown because of it.
  void UpdateZenzRejections(const mozc::commands::Command& command,
                            UndoEntry* undo_entry);
  // Undo of a commit takes back what it did to the turned-down changes.
  void UndoZenzRejections(UndoEntry& entry, bool can_persist);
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
      absl::string_view fixed, absl::string_view prefix,
      const engine::ConversionPreferences& preferences,
      std::vector<size_t>* reading_correction_offsets,
      const engine::ConversionForCheck* replay = nullptr) const;
  // Selection text and the lookup reading have distinct lifetimes.
  bool LoadReconversionReading(absl::string_view text, std::string original);
  bool PrepareSelectionReading();
  bool StartReconversion(commands::Command* command, bool show_list = true);
  bool ConvertSelection(commands::Command* command, bool use_history,
                        bool show_list = true);
  bool StartConversionWithoutHistory(commands::Command* command);
  bool LeaveTheSelectionOnFailedReconversion(commands::Command* command);
  ImeContext::State state_before_reconversion_ = ImeContext::PRECOMPOSITION;
  void ResumeCommandSequenceAfterReconversion(
      mozc::commands::Command* command) const;
  // Check an explicit conversion before showing the candidate list.
  bool MaybeStartZenzVerifyOnSpace(
      mozc::commands::Command* command,
      const engine::ConversionPreferences& preferences,
      bool show_candidate_window, bool initial_reconversion = false);
  // Shows the conversion Space asked for: along `prefix` (Zenz's fix) when it
  // is not empty, otherwise Mozc's.
  // `reason` says how the check ended, in the output's Zenz debug text.
  bool FinishZenzVerifyOnSpace(mozc::commands::Command* command,
                               std::string prefix,
                               absl::string_view reason);
  void PrepareZenzLookup(PendingZenzLiveCorrection& check,
                         LookupPurpose purpose, const std::string& baseline,
                         std::string prefix, const std::string& expected);
  std::optional<engine::ConversionForCheck> TakeZenzLookup(
      PendingZenzLiveCorrection& check, LookupPurpose purpose,
      const std::string& baseline, const std::string& prefix);
  void CheckZenzSuggestion(PendingZenzLiveCorrection& check);
  bool NeedsFocusPlan() const;
  std::optional<uint64_t> CaptureFocusRevision() const;
  bool SubmitFocusCandidate(const std::string& baseline);
  bool RerankEnabled() const;
  bool RerankEnabledOnSpace() const;
  bool CanCompareHomophones() const;
  int64_t ReviewBudgetMsec() const;
  bool ReviewAllowed() const;
  bool CanStartReview() const;
  bool CanRerankSentence() const;
  void MaybePrepareRerank();
  bool SubmitNearbySpellings();
  bool SubmitLocalComparison(ZenzVerifyFixer::LocalComparison plan,
                             const std::string& reading,
                             const std::vector<std::string>& values);
  bool SubmitNamedWindow(const std::string& baseline);
  std::optional<engine::ConversionForCheck> CheckFocusPath(
      const std::string& baseline, const std::string& target,
      const engine::ConversionPreferences& preferences,
      bool homophone = false) const;
  void PrepareReplay(const std::string& baseline,
                     const ZenzVerifyFixer::FocusSentence& candidate,
                     size_t source = 0);
  bool SubmitRerank(const std::string& baseline);
  bool ValidateFocusCandidate(const std::string& baseline,
                              std::vector<size_t>* offsets,
                              bool homophone = false);
  // Runs the check and fix of ZenzCheck() until it needs Zenz (then
  // asks and waits) or ends (then shows the result).
  bool AdvanceZenzVerifyCorrection(mozc::commands::Command* command);
  // The preferences live conversion converts with.
  engine::ConversionPreferences LiveConversionPreferences() const;
  commands::Preedit BuildZenzLivePreedit() const;
  bool RevertZenzLiveCorrectionToNormalConversion(
      mozc::commands::Command* command);
  // Keeps the changes Ctrl+Delete put back, for the rest of the composition.
  void NoteZenzRevertedChanges(
      const std::vector<engine::ZenzPlacedChange>& changes);
  void NoteZenzFixPutAside();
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
  bool PrepareLiveChoiceForLearning(absl::string_view shown);
  bool CommitDisplayedCorrection(commands::Command* command);


  // The fix taken, while the live text is still the one it fixed: what is
  // on screen. Null otherwise.
  const ZenzLiveShown* VisibleZenzFix() const;
  ZenzLiveShown* VisibleZenzFix();
  void CancelPendingZenzLiveCorrection();
  void ClearZenzLiveCorrectionState();

  // Fill command's output according to the current state.
  void OutputFromState(mozc::commands::Command* command);
  void Output(mozc::commands::Command* command);
  void MaybeUpdateCandidateActionFooter(mozc::commands::Output* output) const;
  // Marks the first of the suggestions shown while typing with Tab, as the
  // chosen rows are with their numbers, while Tab enters the predictions.
  void ProjectPassiveSuggestions(mozc::commands::Output* output);
  void MarkPredictionKey(mozc::commands::Output* output) const;
  bool TabEntersPredictions() const;
  void OutputMode(mozc::commands::Command* command) const;
  void OutputComposition(mozc::commands::Command* command) const;
  void OutputKey(mozc::commands::Command* command) const;

  bool ExecuteCommandSequence(
      const mozc::keymap::CommandSequence& command_sequence,
      mozc::commands::Command* command);

  // Continue a binding whose first command already produced output.
  bool ExecuteRemainingCommands(const keymap::CommandSequence& sequence,
                                commands::Command* command);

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

  // A key resolves its binding first. A session command specifies its
  // live text use and output handling together in CommandPolicy::For.
  enum class LiveTextUse;
  enum class InputHandling;
  struct CommandPolicy;
  struct InputPersistenceScope;
  void BeginInput(commands::Command* command);
  void CancelCommandSequence();
  LiveTextUse GetLiveTextUse(keymap::ConversionState::Commands command,
                             const commands::KeyEvent& key) const;
  // Returns whether the operation uses the result of a pending check.
  bool PrepareLiveText(LiveTextUse use,
                       absl::Time latest = absl::InfiniteFuture());
  void FinishInput(commands::Command* command, InputHandling handling);
  bool SwitchCompositionMode(commands::Command* command);
  bool ExecuteSessionCommand(commands::Command* command);

  // SendKey, or the Kana key pressed twice (TOGGLE_HIRAGANA_KATAKANA) with
  // toggle_hiragana_katakana: the path of the key bound to DisplayAsHiragana
  // or DisplayAsFullKatakana, whatever the keys are bound to.
  bool SendKeyInternal(commands::Command* command,
                       bool toggle_hiragana_katakana);
  bool SendKeyDirectInputState(const commands::KeyEvent& binding_key,
                               commands::Command* command);
  bool SendKeyPrecompositionState(const commands::KeyEvent& binding_key,
                                  commands::Command* command);
  bool ResolveCompositionBinding(const commands::KeyEvent& binding_key,
                                 std::vector<std::string>* sequence) const;
  bool SendKeyCompositionState(const commands::KeyEvent& binding_key,
                               commands::Command* command,
                               bool toggle_hiragana_katakana);
  struct ConversionBinding;
  ConversionBinding ResolveConversionBinding(
      const commands::KeyEvent& binding_key,
      const commands::KeyEvent& input_key,
      bool toggle_hiragana_katakana) const;
  bool SendKeyConversionState(const commands::KeyEvent& binding_key,
                              commands::Command* command,
                              bool toggle_hiragana_katakana);
  // Plain Backspace on a conversion: cuts the last character of the reading.
  bool BackspaceInConversion(commands::Command* command);
  bool TryCandidateShortcut(commands::Command* command);
  bool CanContinueConversion(const commands::Input& input) const;
  void ResumeConversionForTyping();
  // With live conversion: the conversion shown becomes the live text, to be
  // edited on as while typing (Backspace, letters): the words shown stay.
  void TakeConversionAsLiveText();
  // A key that changes the kind of characters on a prediction chosen (Tab):
  // the prediction's reading becomes the composition, converted as one
  // segment, for the key to turn what is shown.  False, with nothing
  // changed, when there is no prediction to take (English input, nothing
  // chosen).  When the conversion fails, the key acts on what was typed.
  bool AdoptChosenPrediction();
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
      const mozc::commands::KeyEvent& key_event,
      const composer::Composer& composer) const;

  // Handles KeyEvent::activated to support indirect IME on/off.
  bool HandleIndirectImeOnOff(mozc::commands::Command* command);

  // Commits the raw text of the composition.
  bool CommitRawText(commands::Command* command);

  // What a round of the retry key brings back at its end, and what it leaves
  // alone. Every member of Session is in one of these lists: adding one means
  // deciding which (tools/check_learning.py).
  static constexpr std::tuple kRetryRestored{
      &Session::live_conversion_active_,
      &Session::live_conversion_key_,
      &Session::live_conversion_preedit_,
      &Session::live_conversion_value_,
      &Session::live_conversion_preedit_output_,
      &Session::pending_live_conversion_presentation_,
      &Session::zenz_rejection_reverted_,
      &Session::zenz_rejection_withheld_,
      &Session::zenz_space_fix_,
      &Session::zenz_fix_taken_,
      &Session::zenz_reverted_changes_,
      &Session::zenz_fix_put_aside_,
      &Session::pending_reranked_preedit_commit_after_convert_cancel_,
      &Session::pending_reranked_preedit_commit_key_,
      &Session::pending_reranked_preedit_commit_value_,
      &Session::pending_reranked_preedit_commit_segment_keys_,
  };
  // In part, by SetRetryState(): not the clock and the client of the context,
  // and of the correction only a fix shown.
  static constexpr std::tuple kRetryRestoredInPart{
      &Session::context_,
      &Session::zenz_live_,
  };
  static constexpr std::tuple kRetryLeftAlone{
      // Of the operation being handled, or of the screen before it.
      &Session::pending_command_sequence_,
      &Session::command_sequence_generation_,
      &Session::command_sequence_waits_for_reconversion_,
      &Session::pending_command_sequence_key_,
      &Session::settled_zenz_check_output_,
      &Session::zenz_key_fix_unseen_,
      &Session::zenz_commit_segments_,
      &Session::undo_entry_pushed_,
      &Session::live_text_until_redraw_,
      // Of the client, the field, the settings or the scorer.
      &Session::suppress_live_conversion_,
      &Session::zenz_verify_unsupported_,
      &Session::retry_score_pause_,
      &Session::retry_reading_pause_,
      &Session::retry_reading_wait_,
      &Session::retry_clock_,
      &Session::zenz_password_input_,
      &Session::private_input_field_,
      &Session::input_blocks_persistence_,
      &Session::input_protects_field_,
      &Session::last_input_incognito_,
      &Session::client_revision_,
      &Session::delegated_backspace_revision_,
      &Session::zenz_context_assembler_,
      &Session::zenz_live_corrector_,
      // Drawn anew with the text, or never there when a round starts.
      &Session::live_suggestion_,
      &Session::held_live_conversion_display_,
      // Only goes up.
      &Session::zenz_live_generation_,
      // Changed only by what ends the round.
      &Session::undo_contexts_,
      &Session::learning_outside_undo_,
      &Session::state_before_reconversion_,
      &Session::retry_round_,
  };
  template <typename... Values>
  static std::tuple<Values...> ValuesOf(std::tuple<Values Session::*...>);

  // The state the round started from, or the one a text of it is shown in.
  struct RetryState {
    std::unique_ptr<ImeContext> context;
    std::optional<ZenzLiveShown> live_fix;
    decltype(ValuesOf(kRetryRestored)) values;
  };
  RetryState CopyRetryState() const;
  // The same, but for a conversion made for the round.
  RetryState RetryStateWith(std::unique_ptr<ImeContext> context) const;
  void SetRetryState(const RetryState& state);

  // The texts the key goes through, in an order set when it starts, and the
  // state it comes back to. It ends when anything else changes what is shown
  // (EndRetryRoundIfChanged) or the settings, the protection or the field
  // change.
  struct RetryRound {
    RetryState original;
    // Show an unseen first text before looking for alternatives. An empty
    // completed search, unlike this first display, must not run again.
    bool alternatives_ready = false;
    size_t focus_offset = 0;
    std::vector<RetryState> texts;
    // The next of `texts` to show; the original is shown at 0.
    size_t next = 0;
    bool protected_input = false;
    // RetryScreen() after the key.
    std::string screen;
  };
  std::unique_ptr<RetryRound> NewRetryRound() const;
  // Adds the texts made from the conversion on screen, but not `original`.
  // Zenz is waited for until `latest` (real time) at most.
  void FillRetryRound(absl::string_view original, absl::Time latest,
                      RetryRound* round);
  struct MadeRetry {
    RetryProposal proposal;
    std::unique_ptr<ImeContext> context;
  };
  // The first `limit` texts that the converter can make, in their order.
  std::vector<MadeRetry> MakeRetries(
      const ImeContext& base, std::vector<RetryProposal> proposals,
      const absl::flat_hash_set<std::string>& seen, size_t limit) const;
  // The texts to show by Zenz's scores of them, or nullopt: Zenz may not be
  // asked, or did not answer for all of them in time. Changes no text.
  std::optional<std::vector<MadeRetry>> ScoreRetries(
      const ImeContext& base, const std::vector<engine::RetrySegment>& segments,
      const absl::flat_hash_set<std::string>& seen, absl::Time deadline,
      absl::FunctionRef<bool()> meanwhile);
  bool MayScoreRetries();
  // Texts of other readings and with other particles, and where they go.
  struct MadeReadings {
    std::vector<std::unique_ptr<ImeContext>> contexts;
    // The index is one of `contexts`.
    std::vector<PlacedReading> placed;
    // Whether the time was over before all of them were known.
    bool late = false;
  };
  // `retries` are the texts of the reading typed, by Zenz's scores if `scored`.
  // At `deadline` it stops: without particles then, and without any correction
  // when not all of them have their scores.
  MadeReadings MakeReadings(const ImeContext& base, absl::string_view original,
                            const std::vector<MadeRetry>& retries,
                            converter::ReadingSearch* search,
                            const absl::flat_hash_set<std::string>& seen,
                            bool scored, absl::Time deadline);
  // Waits for the answer until `deadline` (real time). Until it is there,
  // `meanwhile` is called for one short step after another while it is true.
  std::optional<std::vector<zenz::ZenzTokenInfo>> AskZenzForRetry(
      const std::string& key, const std::string& prompt,
      const std::string& text, absl::Time deadline,
      absl::FunctionRef<bool()> meanwhile);
  // Zenz's fix of Space's conversion is the text on screen, whether the list
  // is open or not (IsZenzSpaceFixShown() is about Ctrl+Delete).
  bool IsTextOfZenzSpaceFix() const;
  // That fix, or the one taken from the live text, while it is on screen.
  std::optional<ZenzFixTaken> FixOfConversion() const;
};

}  // namespace session
}  // namespace mozc

#endif  // MOZC_SESSION_SESSION_H_
