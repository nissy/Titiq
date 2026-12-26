// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// The caret was known when the first part was written. Being unable to read
// it now is no reason to lose the rest: an editing key waits for the caret.
@MainActor
struct RemainderTests: RemainderFixture {
    // ToolResultKeepsItsOriginalEditAcrossClientQueries: a tool result, or a
    // commit IMK asks for (#362), that arrives while the rest waits to be
    // written is not applied. The rest is written once by the next key.
    @Test(arguments: [false, true], [false, true])
    func toolResultAndSubmitWaitForTheRemainder(live: Bool, submit: Bool) throws {
        let rig = try unplaced(live)
        let (doc, revision) = (rig.document, rig.core.revision)
        try #require(pending(rig) == "箸")
        try rig.notify(submit ? .submit(rig.owner) : .toolResult(rig.owner, scriptedReply(commit: "新", consumed: nil)))
        #expect(rig.writes.isEmpty && rig.log.isEmpty && rig.requests.isEmpty && rig.core.revision == revision)
        #expect(doc.text == "前この後" && pending(rig) == "箸")
        doc.reportedSelection = nil
        rig.clearLog()
        #expect(try rig.key(.return, scriptedReply(commit: "箸", live: live)) == .consumed)
        #expect(rig.log.filter { $0 == .mark }.count == 1 && rig.log.filter { $0 == .commit }.count == 1)
        #expect(doc.text == "前この箸後" && doc.mark == nil && !rig.core.hasRemainder)
    }

    // A tool result starts while no suffix is pending. The field calls
    // back during observation, and the new split must supersede that result.
    @Test(arguments: [false, true])
    func splitDuringToolObservationOwnsTheRemainder(live: Bool) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        rig.duringObservation = { driver in
            driver.afterWrite = { $0.document.reportedSelection = .unavailable }
            try driver.key(.other, scriptedReply("箸", commit: "この", live: live))
        }
        try rig.notify(.toolResult(rig.owner, scriptedReply(commit: "新", consumed: nil)))
        try #require(pending(rig) == "箸" && doc.text == "前この後")
        doc.reportedSelection = nil
        try rig.key(.return, scriptedReply(commit: "箸", live: live))
        #expect(doc.text == "前この箸後" && doc.mark == nil && !rig.core.hasRemainder)
    }

    // A second activation of the same field is no departure. The rest is
    // still written once, and the key that asked for it goes on.
    @Test(arguments: [false, true])
    func reactivationDuringTheCheckKeepsTheRemainder(live: Bool) throws {
        let rig = try unplaced(live)
        let doc = rig.document
        doc.reportedSelection = nil
        var activations = 0
        doc.onTextRead = { [unowned doc] in
            doc.onTextRead = nil
            activations += 1
            do { try rig.activate(doc) } catch { Issue.record(error) }
        }
        let answer = try rig.key(.return, scriptedReply(commit: "箸", live: live))
        doc.onTextRead = nil
        #expect(activations == 1 && answer == .consumed)
        #expect(rig.log.filter { $0 == .mark }.count == 1 && rig.log.filter { $0 == .commit }.count == 1)
        #expect(doc.text == "前この箸後" && doc.mark == nil && !rig.core.hasRemainder)
    }

    // One key at most: theRestIsKeptWhileItCanBePlaced has the next (#435).
    @Test(arguments: [false, true], [KeyKind.return, .space, .delete, .tab, .other])
    func editingKeyWaitsForTheCaretOfTheRemainder(live: Bool, key: KeyKind) throws {
        let rig = try unplaced(live)
        let doc = rig.document
        #expect(try rig.key(key) == .consumed && pending(rig) == "箸")
        #expect(!rig.log.contains(.reset) && !rig.log.contains(.key) && rig.writes.isEmpty)
        #expect(doc.text == "前この後" && doc.selection == 3..<3)
        // The next key restores the rest once and then has its own meaning.
        doc.reportedSelection = nil
        rig.duringSend = { _ in #expect(doc.text == "前この箸後" && doc.mark == 3..<4) }
        let answer = try rig.key(.return, scriptedReply(commit: "箸", live: live))
        #expect(answer == .consumed)
        #expect(doc.text == "前この箸後" && doc.mark == nil && doc.selection == 4..<4)
        #expect(rig.log.filter { $0 == .key || $0 == .mark || $0 == .commit } == [.mark, .key, .commit])
    }

    // The caret can also become unreadable after the key has observed it.
    enum Moment: CaseIterable { case beforeWrite, whileReadingThePrefix }

    @Test(arguments: [false, true], Moment.allCases)
    func editingKeyWaitsWhenTheCaretDisappearsBeforeTheWrite(live: Bool, moment: Moment) throws {
        for key in [KeyKind.return, .space, .delete, .tab, .other, .character, .escape] {
            let rig = try unplaced(live)
            let doc = rig.document
            doc.reportedSelection = nil
            switch moment {
            case .beforeWrite: rig.beforeWrite = { (_: CoreRig) in doc.reportedSelection = .unavailable }
            case .whileReadingThePrefix: doc.onTextRead = { doc.reportedSelection = .unavailable }
            }
            let typing = key == .character
            let answer = try rig.key(key, typing ? scriptedReply("い", live: live) : nil)
            doc.onTextRead = nil
            let waits = !typing && key != .escape
            #expect(answer == .consumed, "\(key)")
            #expect(pending(rig) == (waits ? "箸" : nil), "\(key)")
            #expect(doc.text == (typing ? "前このい後" : "前この後"), "\(key)")
            guard waits else { continue }
            #expect(!rig.log.contains(.reset) && !rig.log.contains(.key) && rig.writes.isEmpty, "\(key)")
        }
    }

    @Test(arguments: [false, true], [KeyKind.arrow, .eisu, .kana])
    func otherKeysKeepTheirRoleWhenTheCaretDisappearsBeforeTheWrite(live: Bool, key: KeyKind) throws {
        let rig = try unplaced(live)
        rig.document.reportedSelection = nil
        rig.beforeWrite = { $0.document.reportedSelection = .unavailable }
        let answer = try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
        #expect(answer == (key == .arrow ? .passThrough : .consumed))
        #expect(pending(rig) == (key == .arrow ? "箸" : nil))
        #expect(rig.core.mode == (key == .eisu ? .direct : .hiragana))
        #expect(rig.writes.isEmpty && rig.document.text == "前この後")
    }

    // Pressing and releasing Shift alone asks for nothing here. The rest stays
    // and the application still sees the release.
    @Test(arguments: [false, true], [false, true])
    func modifierAloneKeepsTheUnplacedRemainder(live: Bool, atWrite: Bool) throws {
        for hidden in [false, true] {
            let rig = try unplaced(live)
            let doc = rig.document
            let hide = {
                if hidden {
                    doc.reportedSelection = nil
                    doc.reportedMark = .unavailable
                } else { doc.reportedSelection = .unavailable }
            }
            if atWrite {
                doc.reportedSelection = nil
                rig.beforeWrite = { (_: CoreRig) in hide() }
            } else { hide() }
            let answer = try rig.drive(.modifier(rig.owner, .other), reply: nil, then: nil)
            #expect(answer == .passThrough && pending(rig) == "箸", "\(hidden)")
            #expect(rig.writes.isEmpty && !rig.log.contains(.key) && !rig.log.contains(.reset))
        }
    }

    @Test(arguments: [false, true])
    func modeSwitchLeavesTheUnplacedRemainder(live: Bool) throws {
        let rig = try unplaced(live)
        try rig.notify(.mode(rig.owner, .direct))
        #expect(rig.core.mode == .direct && !rig.core.hasRemainder)
        #expect(rig.writes.isEmpty && rig.document.text == "前この後")
    }

    @Test(arguments: [false, true], [KeyKind.space, .delete, .tab, .other])
    func firstKeyAfterTheCaretReturnsActsOnTheRemainder(live: Bool, key: KeyKind) throws {
        let rig = try unplaced(live)
        _ = try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
        rig.document.reportedSelection = nil
        rig.duringSend = { #expect($0.document.text == "前この箸後" && $0.document.mark == 3..<4) }
        let answer = try rig.key(key, scriptedReply("端", live: live))
        #expect(answer == .consumed && !rig.core.hasRemainder)
        #expect(rig.document.text == "前この端後" && rig.document.mark == 3..<4)
    }

}

extension RemainderTests {
    // The same caret and length do not prove the text before it.
    private func changedPrefix(_ live: Bool) throws -> CoreRig {
        let rig = try unplaced(live)
        let doc = rig.document
        doc.reportedSelection = nil
        try doc.replace("その", at: 1..<3)
        doc.selection = 3..<3
        return rig
    }

    // A click during cleanup must not take Return away from the application.
    @Test(arguments: [false, true], [false, true])
    func editingKeyDoesNotRestoreAfterAChangedPrefix(live: Bool, click: Bool) throws {
        let rig = try changedPrefix(live)
        let doc = rig.document
        var clicked = false
        if click {
            rig.beforeSend = { driver in
                clicked = true
                try driver.notify(.click(driver.owner))
            }
        }
        let answer = try rig.key(.return)
        try #require(clicked == click)
        #expect(answer == .passThrough && !rig.core.hasRemainder)
        #expect(rig.writes.isEmpty && doc.text == "前その\n後")
        try rig.press(.text("う"), character: "u")
        try rig.press(.enter)
        #expect(doc.text == "前その\nう後" && doc.mark == nil)
    }

    // Once another key starts a new mark, a delegated Return would replace
    // that mark with a newline. Use key() so the application actually acts.
    @Test(arguments: [false, true], [false, true])
    func returnCannotReplaceANewerMarkDuringReset(live: Bool, click: Bool) throws {
        let rig = try changedPrefix(live)
        let doc = rig.document
        var inner: Disposition?
        rig.beforeSend = { driver in
            if click { try driver.notify(.click(driver.owner)) }
            inner = try driver.press(.text("う"), character: "u")
            #expect(doc.text == "前そのう後" && doc.markedText == "う")
        }
        let answer = try rig.key(.return)
        try #require(inner == .consumed)
        #expect(answer == .consumed && !rig.core.hasRemainder)
        #expect(doc.text == "前そのう後" && doc.markedText == "う")
        try rig.press(.enter)
        #expect(doc.text == "前そのう後" && doc.mark == nil)
    }

    // The new mark may already have been committed when Delete returns.
    // A click alone leaves Delete valid only at the original caret.
    enum DuringReset: CaseIterable { case click, selectThenClick, commit, clickThenCommit, commitDuringSend }

    @Test(arguments: [false, true], DuringReset.allCases)
    func deleteCannotEraseANewerCommitDuringReset(live: Bool, event: DuringReset) throws {
        let rig = try changedPrefix(live)
        let doc = rig.document
        var interrupted = false
        let interrupt: CoreRig.Hook = { driver in
            if event == .selectThenClick { doc.selection = 0..<1 }
            if [.click, .selectThenClick, .clickThenCommit].contains(event) {
                try driver.notify(.click(driver.owner))
            }
            if [.commit, .clickThenCommit, .commitDuringSend].contains(event) {
                try driver.press(.text("う"), character: "u")
                try driver.press(.enter)
                #expect(doc.text == "前そのう後" && doc.mark == nil)
            }
            interrupted = true
        }
        if event == .commitDuringSend {
            rig.duringSend = interrupt
        } else {
            rig.beforeSend = interrupt
        }
        let answer = try rig.key(.delete)
        try #require(interrupted)
        #expect(!rig.core.hasRemainder && doc.mark == nil)
        switch event {
        case .click:
            #expect(answer == .passThrough && rig.writes.isEmpty && doc.text == "前そ後")
        case .selectThenClick:
            #expect(answer == .consumed && rig.writes.isEmpty && doc.text == "前その後")
            #expect(doc.selection == 0..<1)
        case .commit, .clickThenCommit, .commitDuringSend:
            #expect(answer == .consumed && doc.text == "前そのう後")
        }
    }

    // Nobody pressed a key, so a late correction may not discard anything. The
    // deferral retires the one for the whole clause and never reserves another.
    @Test(arguments: [false, true])
    func lateCorrectionKeepsTheUnplacedRemainder(live: Bool) throws {
        func correction(_ reading: String) -> Reply.Callback {
            .init(action: .correction, generation: 1, reading: reading, delayMilliseconds: 10)
        }
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("この箸", callback: correction("このはし"), live: live))
        let due = try #require(rig.timer.reservation)
        try #require(rig.core.currentReservation?.notice == due.notice)
        rig.afterWrite = { $0.document.reportedSelection = .unavailable }
        try rig.key(.other, scriptedReply("箸", commit: "この", callback: correction("はし"), live: live))
        try #require(pending(rig) == "箸")
        #expect(rig.core.currentReservation == nil)
        rig.clearLog()
        rig.clock = due.due
        try rig.notify(.correctionDue(due.notice))
        #expect(pending(rig) == "箸" && rig.log.isEmpty)
    }

    // A caret that is readable elsewhere, or protection, is evidence that the
    // old position is no longer ours to wait for.
    @Test(arguments: [false, true], [false, true])
    func editingKeyDoesNotWaitAfterTheCaretMovedOrProtectionBegan(live: Bool, secure: Bool) throws {
        let rig = try unplaced(live)
        let doc = rig.document
        doc.reportedSelection = nil
        if secure { doc.secure = true } else { doc.selection = 4..<4 }
        let answer = try rig.key(.return)
        #expect(answer == .passThrough)
        #expect(!rig.core.hasRemainder && rig.writes.isEmpty)
        #expect(doc.text.hasPrefix("前この"))
    }

    // Every other role is unchanged while the caret is unreadable.
    @Test(arguments: [false, true])
    func otherKeysStillLeaveTheUnplacedRemainder(live: Bool) throws {
        var rig = try unplaced(live)
        var answer = try rig.drive(.key(rig.owner, .arrow), reply: nil, then: nil)
        #expect(answer == .passThrough && pending(rig) == "箸")
        answer = try rig.key(.escape)
        #expect(answer == .consumed && !rig.core.hasRemainder && rig.writes.isEmpty)
        #expect(rig.document.text == "前この後")

        rig = try unplaced(live)
        try rig.key(.character, scriptedReply("い", live: live))
        #expect(!rig.core.hasRemainder && rig.document.text == "前このい後")

        rig = try unplaced(live)
        answer = try rig.drive(.key(rig.owner, .unmapped), reply: nil, then: nil)
        #expect(answer == .passThrough && !rig.core.hasRemainder && rig.writes.isEmpty)

        for (key, mode) in [(KeyKind.eisu, InputMode.direct), (.kana, .hiragana)] {
            rig = try unplaced(live)
            try rig.key(key)
            #expect(rig.core.mode == mode && !rig.core.hasRemainder)
            #expect(rig.document.text == "前この後")
        }
    }
}

extension RemainderTests {
    enum Retry: CaseIterable { case same, moved, edited }

    @Test(arguments: [false, true], Retry.allCases)
    func aSecondReturnRequiresTheOriginalCaretAndPrefix(live: Bool, retry: Retry) throws {
        let rig = try unplaced(live)
        let doc = rig.document
        #expect(try rig.key(.return) == .consumed)
        #expect(rig.writes.isEmpty && !rig.log.contains(.key) && !rig.log.contains(.reset))
        #expect(doc.text == "前この後" && doc.mark == nil && doc.selection == 3..<3)
        doc.reportedSelection = nil
        switch retry {
        case .same: break
        case .moved: doc.selection = 4..<4
        case .edited: try doc.replace("その", at: 1..<3)
        }
        let restore = retry == .same
        let answer = try rig.key(.return, restore ? scriptedReply(commit: "箸", live: live) : nil)
        #expect(answer == (restore ? .consumed : .passThrough))
        #expect(doc.text == (restore ? "前この箸後" : retry == .moved ? "前この後\n" : "前その\n後"))
        #expect(doc.mark == nil && doc.selection == (retry == .moved ? 5..<5 : 4..<4))
        #expect(rig.log.filter { $0 == .reset }.count == (restore ? 0 : 1))
        #expect(rig.log.filter { $0 == .key }.count == (restore ? 1 : 0))
        #expect(rig.log.filter { $0 == .mark || $0 == .commit } == (restore ? [.mark, .commit] : []))
    }
}
