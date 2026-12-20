// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// commitComposition in the old controller advances the context, which ends the
// permission to undo at every step that still has only the committed word. It
// is ignored only while insertText runs. Before or after that call it ends the
// right to undo the commit, which itself goes on.
// The old controller also lost the key being handled. This receiver keeps it,
// as submitDuringInitialObservationKeepsTheFirstKey requires.
@MainActor
struct UndoReentryTests: UndoFixture {
    enum UndoStep: CaseIterable { case observation, selection, firstCheck, prepare, secondCheck, lastCheck }

    @Test(arguments: [false, true], UndoStep.allCases)
    func submitDuringUndoKeepsTheCommittedWord(live: Bool, step: UndoStep) throws {
        let rig = try committed(live)
        let doc = rig.document
        let before = doc.textReads
        var submits = 0
        let submit: CoreRig.Hook = { driver in
            submits += 1
            try driver.notify(.submit(driver.owner))
        }
        let read: Int
        switch step {
        case .observation:
            read = 0
            doc.onMarkRead = {
                doc.onMarkRead = nil
                do { try submit(rig) } catch { Issue.record(error) }
            }
        case .selection:
            read = 0
            rig.duringSelectionRead = submit
        case .prepare:
            read = 1
            rig.duringSend = { driver in
                try #require(driver.log.last == .prepareUndo(42))
                try submit(driver)
            }
        case .firstCheck: read = 1
        case .secondCheck: read = 2
        case .lastCheck: read = 3
        }
        if read > 0 && step != .prepare {
            doc.onTextRead = {
                guard doc.textReads - before == read else { return }
                do { try submit(rig) } catch { Issue.record(error) }
            }
        }
        let prepares = read > 1 || step == .prepare
        let revision = rig.core.revision
        try rig.notify(.reedit(rig.owner), reply: prepares ? preview() : nil)
        doc.onTextRead = nil
        #expect(submits == 1)
        #expect(rig.core.revision != revision)
        #expect(doc.textReads - before == read)
        #expect(rig.log.filter { $0 == .prepareUndo(42) }.count == (prepares ? 1 : 0))
        #expect(rig.core.phase.undoTarget == nil)
        expectUntouched(rig, "日本")
        try expectTypingAtEnd(rig, "日本")
    }

    @Test(arguments: [false, true])
    func submitDuringTwoKanaTapsAnswersTheKeyOnce(live: Bool) throws {
        let rig = try committed(live)
        try rig.key(.kana)
        rig.duringSend = { driver in
            try #require(driver.log.last == .prepareUndo(42))
            try driver.notify(.submit(driver.owner))
        }
        let second = try rig.key(.kana, preview())
        #expect(second == .consumed)
        #expect(rig.log.filter { $0 == .prepareUndo(42) }.count == 1)
        #expect(rig.log.filter { $0 == .finish(.consumed) }.count == 2)
        expectUntouched(rig, "日本")
        try expectTypingAtEnd(rig, "日本")
    }

    @Test(arguments: [false, true], [false, true])
    func submitDuringTheKeyAfterACommitKeepsThatKey(live: Bool, sending: Bool) throws {
        let rig = try committed(live)
        let doc = rig.document
        var submits = 0
        let submit: CoreRig.Hook = { driver in
            submits += 1
            try driver.notify(.submit(driver.owner))
        }
        if sending {
            rig.duringSend = submit
        } else {
            doc.onMarkRead = {
                doc.onMarkRead = nil
                do { try submit(rig) } catch { Issue.record(error) }
            }
        }
        let revision = rig.core.revision
        try rig.key(.character, scriptedReply("い", live: live), character: "i")
        #expect(submits == 1)
        #expect(rig.core.revision == revision &+ 1)
        #expect(rig.log.filter { $0 == .key || $0 == .submit || $0 == .reset || $0 == .delegate } == [.key])
        #expect(doc.text == "日本い" && doc.mark == 2..<3)
        try rig.key(.return, scriptedReply(commit: "い", undoID: 43, live: live))
        #expect(doc.text == "日本い" && doc.mark == nil)
        // The next commit is undoable as usual.
        let restored = preview("い", count: 1)
        try rig.notify(.reedit(rig.owner), reply: restored, then: restored)
        #expect(rig.log.filter { $0 == .undo(43) }.count == 1)
        #expect(doc.text == "日本い" && doc.mark == 2..<3)
    }

    enum SubmitPoint: CaseIterable { case beforeTheCall, insideTheCall, checkAfterTheCall }

    @Test(arguments: [false, true], SubmitPoint.allCases)
    func submitOutsideTheCommitCallEndsItsUndo(live: Bool, point: SubmitPoint) throws {
        let doc = FakeDocument()
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("かっこ", live: live))
        var submits = 0
        let submit = { submits += 1; do { try rig.notify(.submit(rig.owner)) } catch { Issue.record(error) } }
        switch point {
        case .beforeTheCall: rig.beforeWrite = { _ in submit() }
        case .insideTheCall: rig.duringWrite = { _ in submit() }
        case .checkAfterTheCall: break
        }
        // The caret between the brackets; reading it is the check after the call.
        rig.afterWrite = { _ in
            doc.selection = 2..<2
            if point == .checkAfterTheCall {
                doc.onSelectedRangeRead = {
                    doc.onSelectedRangeRead = nil
                    submit()
                }
            }
        }
        let revision = rig.core.revision
        try rig.key(.return, scriptedReply(commit: "「」", undoID: 42, cursorOffset: -1, live: live))
        doc.onSelectedRangeRead = nil
        #expect(submits == 1 && doc.text == "前「」後" && doc.mark == nil && doc.selection == 2..<2)
        #expect(!rig.log.contains(.submit))
        let ends = point != .insideTheCall
        #expect((rig.core.revision != revision) == ends)
        #expect(rig.core.phase.undoTarget?.id == (ends ? nil : 42))
    }

    // An unmapped key during the preview stopped the old undo. The word comes
    // back only while the mark and its text, read again before the write, are ours.
    enum KeyPoint: CaseIterable { case insideTheCall, checkAfterTheCall }

    enum AppAction: CaseIterable { case none, endsTheMark, changesTheText, changesBeforeTheWrite, changesTwice }

    @Test(arguments: [false, true], KeyPoint.allCases)
    func unmappedKeyDuringTheUndoMarkStopsTheUndo(live: Bool, point: KeyPoint) throws {
        for app in AppAction.allCases {
            let rig = try undoStoppedByUnmappedKey(live, point)
            let doc = rig.document
            // What the application did with the key.
            switch app {
            case .none: break
            case .endsTheMark: doc.mark = nil
            case .changesTheText: try doc.replace("よむ", at: 0..<2, cursor: 2..<2)
            case .changesBeforeTheWrite, .changesTwice:
                if app == .changesTwice { try doc.replace("よむ", at: 0..<2, cursor: 2..<2) }  // Read, then changed.
                rig.beforeWrite = { _ in
                    rig.beforeWrite = nil
                    try doc.replace(app == .changesTwice ? "よめ" : "よむ", at: 0..<2, cursor: 2..<2)
                }
            }
            rig.clearLog()
            doc.selection = 2..<2
            guard app != .changesBeforeTheWrite && app != .changesTwice else {
                // Refused like any recovery target that moved. This key must
                // not take the text either (#258); the next one ends it.
                let changed = app == .changesTwice ? "よめ" : "よむ"
                #expect(try rig.key(.character) == .consumed)
                #expect(rig.outcomes == [.notAttempted] && doc.text == changed, "\(doc.text)")
                try rig.key(.character, scriptedReply("う", live: live))
                #expect(!rig.log.contains(.undo(42)) && doc.text == changed + "う", "\(doc.text)")
                continue
            }
            try rig.key(.character, scriptedReply("う", live: live))
            let kept = app == .none ? "日本" : (app == .endsTheMark ? "よみ" : "よむ")
            #expect(!rig.log.contains(.undo(42)) && doc.text == kept + "う" && doc.mark == 2..<3, "\(app)")
        }
    }

    private func undoStoppedByUnmappedKey(_ live: Bool, _ point: KeyPoint) throws -> CoreRig {
        let rig = try committed(live)
        let doc = rig.document
        var answer: Disposition?
        let press: CoreRig.Hook = { rig in
            answer = try rig.drive(.key(rig.owner, .unmapped), reply: nil, then: nil)
        }
        switch point {
        case .insideTheCall: rig.duringWrite = press
        case .checkAfterTheCall:
            // The preview write has returned; its check reads the document.
            rig.afterWrite = { rig in
                let once = {
                    doc.onMarkRead = nil
                    doc.onSelectedRangeRead = nil
                    do { try press(rig) } catch { Issue.record(error) }
                }
                doc.onMarkRead = once
                doc.onSelectedRangeRead = once
            }
        }
        try rig.notify(.reedit(rig.owner), reply: preview())
        rig.duringWrite = nil
        rig.afterWrite = nil
        #expect(answer == .passThrough && doc.onMarkRead == nil && doc.onSelectedRangeRead == nil)
        #expect(rig.log.contains(.prepareUndo(42)) && !rig.log.contains(.undo(42)) && doc.mark == 0..<2)
        #expect(doc.text == "よみ")
        return rig
    }
}
