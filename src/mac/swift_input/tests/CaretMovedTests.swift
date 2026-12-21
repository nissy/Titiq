// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// The application can change its text without a key or a click that Titiq
// sees: TextEdit takes Cmd+V in its menu (#415). The caret is then not where
// Titiq's last write left it, and the revision tells the session, which ends
// Undo and the learning it could revert (ClientRevisionChangeEndsUndoAndLearning).
@MainActor
struct CaretMovedTests {
    // How the last edit ended. The session can revert its learning after
    // each of them, but only the first has an Undo in the client (#327).
    enum Ending: CaseIterable { case commit, commitWithoutUndo, typedAndDeleted, restDeleted }

    // What happened before the next key, without Titiq seeing it.
    enum Change: CaseIterable {
        case nothing, protectionCameAndWent, mode
        case unreadable, withheld
        case paste, caretOnly, selectionMade, selectionFromTheCaret, pasteThenTypedAndDeleted
        case protectionThenPaste

        var selection: Range<Int>? {
            switch self {
            case .caretOnly: 1..<1
            case .selectionMade: 1..<3
            case .selectionFromTheCaret: 3..<4
            default: nil
            }
        }

        var moves: Bool {
            switch self {
            case .nothing, .protectionCameAndWent, .mode, .unreadable, .withheld: false
            case .paste, .caretOnly, .selectionMade, .selectionFromTheCaret, .pasteThenTypedAndDeleted,
                 .protectionThenPaste: true
            }
        }
    }

    private func typeAndDelete(_ rig: CoreRig, _ live: Bool) throws {
        try rig.key(.character, scriptedReply("か", live: live))
        try rig.key(.delete, scriptedReply("", live: live))
        try #require(rig.document.mark == nil && rig.core.phase.isIdle)
    }

    private func end(_ ending: Ending, _ live: Bool) throws -> CoreRig {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("かな", live: live))
        switch ending {
        case .commit, .typedAndDeleted:
            try rig.key(.return, scriptedReply(commit: "仮名", undoID: 42, live: live))
            try #require(rig.core.phase.undoTarget?.id == 42)
            if ending == .typedAndDeleted { try typeAndDelete(rig, live) }
        case .commitWithoutUndo: try rig.key(.character, scriptedReply(commit: "仮名", live: live))
        case .restDeleted:
            try rig.key(.directCommand, scriptedReply("な", commit: "仮名", live: live))
            try rig.key(.delete, scriptedReply("", live: live))
        }
        try #require(rig.document.text == "前仮名後" && rig.document.mark == nil)
        try #require(rig.document.selection == 3..<3)
        return rig
    }

    private func perform(_ change: Change, _ rig: CoreRig, _ live: Bool) throws {
        let doc = rig.document
        switch change {
        case .nothing: break
        case .protectionCameAndWent, .protectionThenPaste:
            doc.secure = true
            try rig.key(.kana)
            doc.secure = false
            if change == .protectionThenPaste { try perform(.paste, rig, live) }
        case .mode: try rig.notify(.mode(rig.owner, .fullKatakana))
        case .unreadable: doc.reportedSelection = .unavailable
        case .withheld: doc.reportedSelection = .absent
        case .caretOnly, .selectionMade, .selectionFromTheCaret: doc.selection = try #require(change.selection)
        case .paste, .pasteThenTypedAndDeleted:
            try doc.replace("貼", at: 3..<3)
            try #require(doc.text == "前仮名貼後" && doc.selection == 4..<4)
            if change == .pasteThenTypedAndDeleted { try typeAndDelete(rig, live) }
        }
    }

    @Test(arguments: [false, true], Ending.allCases)
    func aMovedCaretEndsWhatDeleteCouldRevert(live: Bool, ending: Ending) throws {
        for change in Change.allCases {
            let rig = try end(ending, live)
            let before = rig.core.revision
            try perform(change, rig, live)
            rig.clearLog()
            let answer = try rig.key(.delete, scriptedReply(consumed: false))
            #expect(answer == .passThrough)
            let sent = try #require(rig.requests.last)
            guard case .key = sent.kind else { Issue.record("\(change): Delete sent no key"); return }
            #expect((sent.revision != before) == change.moves, "\(change)")
        }
    }

    // The same suffix exists on both sides of the commit. Neither copy
    // proves a continuation, even when the host gave no notification (#442).
    enum AfterDeletes: CaseIterable { case stayed, earlierCopy, laterCopy, selection }

    @Test(arguments: [false, true], [nil, UInt64(42)])
    func onlyDeletesInTheCommitKeepTheAnnouncedRevision(live: Bool, undoID: UInt64?) throws {
        for change in AfterDeletes.allCases {
            let doc = FakeDocument("仮名仮名仮名", selection: 4..<4)
            let rig = try CoreRig(doc, live: live)
            try rig.key(.character, scriptedReply("かな", live: live))
            try rig.key(.return, scriptedReply(commit: "仮名語😀", undoID: undoID, live: live))
            try #require(doc.selection == 9..<9)
            for _ in 0..<2 {
                let before = rig.core.revision
                let answer = try rig.key(.delete, scriptedReply(consumed: false))
                #expect(answer == .passThrough)
                let sent = try #require(rig.requests.last)
                #expect(sent.revision == before)
                #expect(rig.core.phase.undoTarget == nil)
            }
            try #require(doc.text == "仮名仮名仮名仮名" && doc.selection == 6..<6)
            let announced = rig.core.revision
            switch change {
            case .stayed: break
            case .earlierCopy: doc.selection = 2..<2
            case .laterCopy: doc.selection = 8..<8
            case .selection: doc.selection = 6..<7
            }
            try rig.key(.character, scriptedReply("あ", live: live))
            let sent = try #require(rig.requests.last)
            #expect((sent.revision == announced) == (change == .stayed), "\(change)")
        }
    }

    // The first request of the key already carries it: a probe that answered
    // for the old place would be followed by a key for the new one.
    @Test(arguments: [false, true])
    func aProbeAlreadyCarriesTheNewRevision(live: Bool) throws {
        let rig = try CoreRig(live: live, probe: true)
        try rig.key(.character, scriptedReply(commit: "仮名", undoID: 42, live: live))
        let before = rig.core.revision
        try rig.document.replace("貼", at: 3..<3)
        rig.clearLog()
        try rig.key(.delete, scriptedReply(consumed: false))
        #expect(rig.log.filter { [.testKey, .key].contains($0) } == [.testKey, .key])
        #expect(rig.requests.map(\.revision) == [before &+ 1, before &+ 1])
    }

    // A key that went to the application during the write ended what the write
    // would leave: the text stands, and its place does not come back.
    @Test(arguments: [false, true], [false, true])
    func anOvertakenWriteLeavesNoPlace(live: Bool, empty: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("かな", live: live))
        rig.afterWrite = { try $0.key(.unmapped) }
        if empty {
            try rig.key(.delete, scriptedReply("", live: live))
        } else {
            try rig.key(.return, scriptedReply(commit: "仮名", undoID: 42, live: live))
        }
        #expect(rig.core.phase.isIdle && rig.core.phase.restingCaret == nil)
    }

    // A commit written under protection has no place: the one before it is
    // not taken for its own.
    @Test(arguments: [false, true])
    func aProtectedCommitLeavesNoPlace(live: Bool) throws {
        let rig = try end(.commit, live)
        rig.document.secure = true
        try rig.key(.character, scriptedReply(commit: "秘", live: live))
        #expect(rig.document.text == "前仮名秘後" && rig.core.phase.restingCaret == nil)
    }

    // A selection made between two Kana presses ends the pair: the second is
    // a first one, and converts nothing the user has just selected.
    @Test(arguments: [false, true])
    func aSelectionBetweenKanaPressesEndsThePair(live: Bool) throws {
        let rig = try end(.commit, live)
        try rig.key(.kana)
        rig.document.selection = 1..<3
        rig.clearLog()
        try rig.key(.kana)
        #expect(!rig.log.contains(.prepareUndo(42)) && rig.document.selectionReads == 0)
        #expect(rig.document.text == "前仮名後" && rig.document.mark == nil)
    }

    // The converter asks for the caret inside a pair of brackets, and the
    // application leaves it after them. With no Undo too, the caret is kept
    // where it is (#415).
    @Test(arguments: [false, true], [nil, UInt64(42)])
    func aCaretLeftAfterBracketsDidNotMove(live: Bool, undoID: UInt64?) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("かっこ", live: live))
        try rig.key(.return, scriptedReply(commit: "「」", undoID: undoID, cursorOffset: -1, live: live))
        try #require(rig.document.text == "前「」後" && rig.document.selection == 3..<3)
        #expect(rig.core.phase.restingCaret == DocumentRange(location: 3, length: 0))
        let before = rig.core.revision
        try rig.key(.character, scriptedReply("か", live: live))
        #expect(rig.core.revision == before)
    }

    // The application put text before the mark: the place Titiq counted from
    // is no longer the mark's, and no caret is kept from it.
    @Test(arguments: [false, true], [false, true])
    func aMarkThatMovedLeavesNoUnprovenPlace(live: Bool, empty: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("かな", live: live))
        try doc.replace("追", at: 0..<0)
        (doc.mark, doc.selection) = (2..<4, 4..<4)
        if empty {
            try rig.key(.delete, scriptedReply("", live: live))
        } else {
            try rig.key(.character, scriptedReply(commit: "仮名。", live: live))
        }
        #expect(doc.text == (empty ? "追前後" : "追前仮名。後"))
        #expect(rig.core.phase.isIdle && rig.core.phase.restingCaret == nil)
    }

    // TextEdit may report the end of a mark as its start. The caret after an
    // empty mark then proves the place, and a paste still ends the learning.
    @Test(arguments: [false, true])
    func aMarkReportedAtItsEndKeepsTheProvenPlace(live: Bool) throws {
        let rig = try end(.commit, live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("か", live: live))
        let reads = doc.textReads
        doc.reportedMark = DocumentRange(location: 4, length: 1).map(ObservedRange.value)
        try rig.key(.delete, scriptedReply("", live: live))
        doc.reportedMark = nil
        #expect(rig.core.phase.restingCaret == DocumentRange(location: 3, length: 0))
        #expect(doc.textReads == reads)
        let before = rig.core.revision
        try doc.replace("貼", at: 3..<3)
        try rig.key(.delete, scriptedReply(live: live))
        #expect(rig.core.revision != before)
    }

    // The place of a commit with no Undo is asked for after the write. What
    // comes in the middle keeps the one commit and leaves no place.
    enum Meanwhile: CaseIterable { case departure, protection }

    @Test(arguments: [false, true], Meanwhile.allCases)
    func askingForThePlaceCanBeInterrupted(live: Bool, meanwhile: Meanwhile) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("かっこ", live: live))
        rig.clearLog()
        var asked = false
        rig.afterWrite = { [unowned doc] driver in
            doc.onSelectedRangeRead = { [unowned doc, unowned driver] in
                doc.onSelectedRangeRead = nil
                asked = true
                switch meanwhile {
                case .protection: doc.secure = true
                case .departure: #expect(throws: Never.self) { try driver.deactivate() }
                }
            }
        }
        try rig.key(.return, scriptedReply(commit: "「」", cursorOffset: -1, live: live))
        #expect(asked && doc.text == "前「」後" && doc.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == 1 && doc.protectedReads == 0)
        #expect(rig.core.phase.restingCaret == nil)
    }
}
