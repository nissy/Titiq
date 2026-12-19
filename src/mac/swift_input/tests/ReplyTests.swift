// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
import TitiqReplyFixture
@testable import TitiqInput

struct ReplyTests {
    @Test func delayedCommandRetainsItsSequenceGeneration() throws {
        let reply = Reply(TitiqResumeReply(45))
        let callback = try #require(reply.callback)
        // RESUME_COMMAND_SEQUENCE has no branch: it is forwarded unchanged.
        #expect(callback.action == .other)
        #expect(callback.delayMilliseconds == 45)
        #expect(callback.generation == nil)
        let command = try #require(callback.commandData)
        #expect(TitiqMatchesResumeCommand(command))
        #expect(reply.renderData == nil)
        #expect(reply.launchTool == nil)
        #expect(reply.url == nil)
    }

    @Test(arguments: [true, false])
    func immediateCommandKeepsAbsentAndZeroDelaysDistinct(_ reconvert: Bool) throws {
        let reply = Reply(TitiqImmediateReply(reconvert))
        let callback = try #require(reply.callback)
        let command: Reply.CallbackAction = reconvert ? .reconvert : .undo
        let delay: UInt32? = reconvert ? 0 : nil
        #expect(callback.action == command)
        #expect(callback.delayMilliseconds == delay)
        #expect(callback.commandData?.isEmpty == false)
        #expect(reply.launchTool == .wordRegister)
        #expect(reply.url == "https://example.invalid/")
        #expect(reply.renderData == nil)
    }

    @Test func correctionCommandIsNamedByTheBridge() throws {
        let callback = try #require(Reply(TitiqCorrectionReply("かり")).callback)
        #expect(callback.action == .correction && callback.isCorrection)
    }

    // The bridge names each tool and NO_TOOL launches nothing. The enum's
    // values are never the protobuf numbers.
    @Test(arguments: [(Int32(0), nil), (1, .config), (2, .dictionary), (3, .wordRegister)]
          as [(Int32, Reply.Tool?)])
    func toolModeIsNamedByTheBridge(mode: Int32, tool: Reply.Tool?) {
        #expect(Reply(TitiqLaunchReply(mode)).launchTool == tool)
    }

    private func writes(sent: Bool = true, consumed: Bool? = true,
                        error: Int32? = nil, result: String? = nil, mark: String? = nil,
                        cursor: UInt32? = nil, replacing: Bool = true) -> ReplyWrites {
        let commit = result.map {
            Reply.Commit(type: 1, text: $0, key: nil, cursorOffset: nil, undoID: nil)
        }
        let preedit = mark.map { text in
            let segment = Reply.Segment(annotation: 1, value: text,
                                        scalarCount: UInt32(text.unicodeScalars.count),
                                        key: nil, pendingRoman: nil, correctedReading: nil,
                                        readingCorrectionType: nil)
            return Reply.Preedit(cursor: cursor, highlightedPosition: nil, toggleable: nil,
                                 segments: [segment])
        }
        let live = Reply.Live(conversion: nil, pending: nil, reading: nil,
                              correctionPending: nil, precedingTextRequestLength: nil)
        let reply = Reply(sent: sent, sessionID: nil, error: error.map(Reply.Error.init(wireValue:)),
                          consumed: consumed, privateInput: nil, mode: nil, status: nil,
                          result: commit, preedit: preedit, deletion: nil, candidates: nil,
                          callback: nil, live: live, replayKeyAfterCommit: nil)
        return ReplyWrites(reply, replacing: replacing)
    }

    @Test func unknownValuesDoNotEnableDirectInputOrReportSuccess() {
        #expect(InputMode(wireValue: 0) == .direct)
        #expect(InputMode(wireValue: 3) == .halfASCII)
        #expect(InputMode(wireValue: 6) == nil)
        #expect(Reply.Error(wireValue: 2) == .restoreFailed)
        #expect(Reply.Error(wireValue: 20) == .unknown(20))
    }

    @Test func firstMarkAndReturnAreSeparateOperations() {
        guard case .single(.mark(let text, let cursor)) =
            writes(mark: "あ", cursor: 1, replacing: false)
        else { Issue.record("Expected one new mark"); return }
        #expect(text == "あ")
        #expect(cursor.location == 1)
        guard case .single(.commit(let result)) = writes(result: "あ")
        else { Issue.record("Expected exactly one commit"); return }
        #expect(result == "あ")
    }

    @Test func combinedReplyNeedsAnIndependentTargetCheck() {
        guard case .split(let first, let rest, let cursor) =
            writes(result: "今日は", mark: "い", cursor: 1)
        else { Issue.record("Partial commit must not be an ordinary write"); return }
        #expect(first == "今日は")
        #expect(rest == "い")
        #expect(cursor.location == 1)
    }

    @Test func emptyFieldsDoNotCreateASplitCommit() {
        guard case .single(.commit("日本")) = writes(result: "日本", mark: "", cursor: 0),
              case .single(.mark("い", _)) = writes(result: "", mark: "い", cursor: 1)
        else { Issue.record("Both halves require actual text"); return }
    }

    @Test func failedAndUnconsumedRepliesDoNotClearTheMark() {
        for outcome in [writes(sent: false), writes(error: 2), writes(consumed: nil),
                        writes(consumed: false), writes(mark: "い", cursor: 2)] {
            switch outcome {
            case .none, .unresolved: break
            case .single, .split: Issue.record("Unexpected write")
            }
        }
        guard case .single(.mark(let text, _)) = writes()
        else { Issue.record("A consumed cancellation must clear its mark"); return }
        #expect(text.isEmpty)
    }
}

// Feed actual serialized commands through the same Core used for ordinary
// keys. A callback must not acquire a second disposition for the shortcut.
@MainActor
struct CallbackTests {
    // Same final insertion as MozcImkInputControllerTest::ExpectNextCommitAtEnd.
    private func expectNextCommitAtEnd(_ rig: CoreRig, _ text: String) throws {
        #expect(rig.document.text == text)
        let end = text.utf16.count
        rig.document.selection = end..<end
        try rig.key(.character, scriptedReply(commit: "う"))
        #expect(rig.document.text == text + "う")
    }

    // mozc_imk_input_controller_test.mm, reconvertResultReplacesTheSelectionOnlyOnce.
    @Test(arguments: [false, true])
    func reconversionUsesTheSelectionExactlyOnce(live: Bool) throws {
        let rig = try CoreRig(FakeDocument("前あ後", selection: 1..<2), live: live)
        let command = try #require(Reply(TitiqImmediateReply(true)).callback)
        try rig.key(.other, scriptedReply(callback: command), then: scriptedReply(commit: "foo"))
        let span = try #require(DocumentRange(location: 1, length: 1))
        #expect(rig.writes.map(\.target) == [.selection(span)])
        try expectNextCommitAtEnd(rig, "前foo後")
    }

    // mozc_imk_input_controller_test.mm, reconvertWithoutTextNeverReplacesAnEarlierSelection.
    @Test(arguments: [false, true])
    func failedReconversionDoesNotLeaveAReplacementRange(live: Bool) throws {
        let command = try #require(Reply(TitiqImmediateReply(true)).callback)
        for result in [scriptedReply(), scriptedReply(consumed: false), scriptedReply("")] {
            let rig = try CoreRig(FakeDocument("前あ\nい後", selection: 1..<4), live: live)
            try rig.key(.other, scriptedReply(callback: command), then: result)
            #expect(rig.writes.isEmpty)
            try expectNextCommitAtEnd(rig, "前あ\nい後")
        }
    }

    // mozc_imk_input_controller_test.mm, reconvertChecksTheSelectionAndItsTextAfterTheResponse.
    @Test(arguments: [false, true], [false, true])
    func reconversionRechecksSelectionAndText(live: Bool, moved: Bool) throws {
        let rig = try CoreRig(FakeDocument("前日本後", selection: 1..<3), live: live)
        rig.duringSend = { driver in
            if moved {
                driver.document.selection = 4..<4
            } else {
                try driver.document.replace("東京", at: 1..<3)
                driver.document.selection = 1..<3
            }
        }
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("にほん"))
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        #expect(rig.writes.isEmpty)
        try expectNextCommitAtEnd(rig, moved ? "前日本後" : "前東京後")
    }

    @Test(arguments: [false, true])
    func undoShortcutWaitsForThePreviewToBeWritten(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("日本"))
        try rig.key(.return, scriptedReply(commit: "日本", undoID: 42))
        rig.clearLog()
        let undo = scriptedReply("にほん", deletion: .init(offset: -2, length: 2))
        let command = try #require(Reply(TitiqImmediateReply(false)).callback)
        try rig.key(.other, scriptedReply(callback: command), then: undo, third: undo)
        let important: [CoreRig.Action] = [.key, .prepareUndo(42), .mark, .undo(42), .finish(.consumed)]
        #expect(rig.log.filter { important.contains($0) } == important)
        #expect(!rig.log.contains(.reserve))
        #expect(rig.document.text == "前にほん後")
        #expect(rig.document.mark == 1..<4)
    }

    @Test(arguments: [false, true])
    func aToolReadDoesNotClaimTheFollowingReconversion(live: Bool) throws {
        let rig = try CoreRig(FakeDocument("前日本後", selection: 1..<3), live: live)
        // The fake executor records the URL and tool without launching anything.
        try rig.key(.other, Reply(TitiqImmediateReply(true)), then: scriptedReply("日本"))
        let effects = rig.log.filter { [.external, .readSelection, .reconvert].contains($0) }
        #expect(effects == [.external, .readSelection, .external, .readSelection, .reconvert])
        #expect(rig.document.markedText == "日本")
        #expect(rig.document.text == "前日本後")
    }

    @Test(arguments: [false, true])
    func reverseShortcutUsesTheCurrentSelectionAndOriginalCommand(live: Bool) throws {
        let rig = try CoreRig(FakeDocument("前日本後", selection: 1..<3), live: live)
        let command = try #require(Reply(TitiqImmediateReply(true)).callback)
        try rig.key(.other, scriptedReply(callback: command), then: scriptedReply("日本"))
        #expect(rig.log.contains(.readSelection))
        #expect(rig.log.filter { $0 == .reconvert }.count == 1)
        #expect(rig.requests.last?.reconversionCallback?.commandData == command.commandData)
        #expect(!rig.log.contains(.reserve))
        #expect(rig.document.text == "前日本後")
        #expect(rig.document.mark == 1..<3)
    }

    @Test(arguments: [false, true], [UInt32(0), 45])
    func resumeDoesNotRequireAnExistingMark(live: Bool, delay: UInt32) throws {
        let rig = try CoreRig(live: live)
        let command = Reply(TitiqResumeReply(delay))
        if delay > 0 {
            try rig.key(.other, command)
            let reservation = try #require(rig.reservation)
            #expect(rig.writes.isEmpty)
            #expect(rig.requests.count == 1)
            rig.clock = reservation.2
            let due = Event.Kind.correctionDue(reservation.0, reservation.1)
            try rig.fireTimer(scriptedReply("あ"))
            try rig.notify(due)
        } else {
            try rig.key(.other, command, then: scriptedReply("あ"))
            #expect(!rig.log.contains(.reserve))
        }
        #expect(rig.log.filter { $0 == .callback(.other) }.count == 1)
        #expect(rig.log.filter { $0 == .finish(.consumed) }.count == 1)
        #expect(rig.document.text == "前あ後")
        #expect(rig.document.mark == 1..<2)
        guard let last = rig.requests.last, case .callback(let sent) = last.kind else {
            Issue.record("No command reached the client")
            return
        }
        let data = try #require(sent.commandData)
        #expect(TitiqMatchesResumeCommand(data))
    }

    @Test(arguments: [false, true])
    func switchingFieldsInvalidatesTheResume(live: Bool) throws {
        try checkResume(live: live, delay: 45)
    }

    fileprivate func checkResume(live: Bool, delay: UInt32) throws {
        let first = FakeDocument()
        let rig = try CoreRig(first, live: live)
        let second = FakeDocument("別欄")
        let changeField: (CoreRig) throws -> Void = { driver in
            driver.document = second
            driver.owner = Owner(controller: driver.owner.controller, field: FieldID(2),
                                 activation: ActivationID(2))
            try driver.notify(.activate(driver.owner, live: driver.liveFields))
        }
        if delay == 0 { rig.duringSend = changeField }
        try rig.key(.other, Reply(TitiqResumeReply(delay)))
        if delay > 0 {
            let pending = try #require(rig.reservation)
            try changeField(rig)
            rig.clock = pending.2
            try rig.fireTimer()
        }
        #expect(!rig.log.contains(.callback(.other)))
        #expect(rig.writes.isEmpty)
        #expect(first.text == "前後")
        #expect(second.text == "別欄")
    }
}

extension ResilienceTests {
    @Test(arguments: [false, true])
    func switchingFieldsDuringSendInvalidatesTheImmediateResume(live: Bool) throws {
        try CallbackTests().checkResume(live: live, delay: 0)
    }

    enum WhileReading: CaseIterable { case stays, switches, leavesThenSwitches, leaves }

    // The word register opens once with the selected text, or empty when
    // the field is left or replaced while the selection is read (#261).
    @MainActor
    @Test(arguments: [false, true], [false, true])
    func wordRegisterOpensEmptyWhenTheFieldChangesWhileReading(live: Bool, viaKey: Bool) throws {
        for change in WhileReading.allCases {
            let first = FakeDocument("前日本後", selection: 1..<3)
            let rig = try CoreRig(first, live: live)
            let other = FakeDocument("別")
            switch change {
            case .stays: break
            case .switches: rig.duringSelectionRead = { try $0.activate(other, deactivateFirst: false) }
            case .leavesThenSwitches: rig.duringSelectionRead = { try $0.activate(other) }
            case .leaves: rig.duringSelectionRead = { try $0.deactivate() }
            }
            if viaKey {
                var reply = scriptedReply(nil)
                reply.launchTool = .wordRegister
                #expect(try rig.key(.other, reply) == .consumed, "\(change)")
            } else {
                try rig.notify(.registerWord(rig.owner))
            }
            let expected = CoreRig.Launch(tool: .wordRegister, selection: change == .stays ? "日本" : nil)
            #expect(rig.launches == [expected], "\(change)")
        }
    }

    // Only the word register opens for a replaced operation, and then empty.
    @Test func onlyTheWordRegisterOpensForAReplacedOperation() {
        let word = ExternalAction.registerWord(selection: "日本")
        #expect(word.launch(current: true, normal: true)! == (.wordRegister, "日本"))
        #expect(word.launch(current: true, normal: false)! == (.wordRegister, nil))
        #expect(word.launch(current: false, normal: true)! == (.wordRegister, nil))
        #expect(ExternalAction.launch(.dictionary).launch(current: true, normal: true)! == (.dictionary, nil))
        #expect(ExternalAction.launch(.dictionary).launch(current: false, normal: true) == nil)
        #expect(ExternalAction.open("https://example.invalid/").launch(current: true, normal: true) == nil)
    }

    // #259: a display and a request name the edit they belong to, so a new
    // edit, or none, never inherits a writing direction stated for another.
    @MainActor
    @Test(arguments: [false, true])
    func displaysAndRequestsNameTheirEdit(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("に"))
        let first = try #require(rig.core.phase.mark?.version.edit)
        #expect(rig.requests.last?.edit == nil)
        #expect(rig.presentedEdits.last == first)
        try rig.key(.character, scriptedReply("にほ"))
        #expect(rig.requests.last?.edit == first)
        #expect(rig.presentedEdits.last == first)
        // The application ends the mark itself. No display says so.
        rig.document.mark = nil
        try rig.key(.character, scriptedReply("ん"))
        #expect(rig.requests.last?.edit == nil)
        let second = try #require(rig.core.phase.mark?.version.edit)
        #expect(second != first)
        #expect(rig.presentedEdits.last == second)
        try rig.key(.return, scriptedReply(commit: "ん"))
        #expect(rig.requests.last?.edit == second)
        #expect(rig.presentedEdits.last == .some(nil))
    }

    // #259: the rest of a partial commit is the same edit, so a stated
    // direction lasts for the next key on it (WritingDirectionFollowsTheRemainingMark).
    @MainActor
    @Test(arguments: [false, true])
    func restOfAPartialCommitKeepsItsEdit(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("にほんご", live: live))
        let edit = try #require(rig.core.phase.mark?.version.edit)
        try rig.key(.space, scriptedReply("ご", commit: "日本", live: live))
        try #require(rig.document.text == "前日本ご後" && rig.document.mark == 3..<4)
        #expect(rig.core.phase.mark?.version.edit == edit)
        #expect(rig.presentedEdits.last == edit)
        try rig.key(.arrow, scriptedReply("ご", live: live))
        #expect(rig.requests.last?.edit == edit)
    }
}
