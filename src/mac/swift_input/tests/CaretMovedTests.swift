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
        case paste, caretOnly, selectionMade, pasteThenTypedAndDeleted

        var moves: Bool {
            switch self {
            case .nothing, .protectionCameAndWent, .mode, .unreadable, .withheld: false
            case .paste, .caretOnly, .selectionMade, .pasteThenTypedAndDeleted: true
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
        case .protectionCameAndWent:
            doc.secure = true
            try rig.key(.kana)
            doc.secure = false
        case .mode: try rig.notify(.mode(rig.owner, .fullKatakana))
        case .unreadable: doc.reportedSelection = .unavailable
        case .withheld: doc.reportedSelection = .absent
        case .caretOnly: doc.selection = 1..<1
        case .selectionMade: doc.selection = 1..<3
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
            let answer = try rig.key(.delete, scriptedReply(consumed: false))
            #expect(answer == .passThrough)
            let sent = try #require(rig.requests.last)
            #expect((sent.revision != before) == change.moves, "\(change)")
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
}
