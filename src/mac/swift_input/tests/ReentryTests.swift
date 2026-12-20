// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
import TitiqReplyFixture
@testable import TitiqInput

// Inside an older call (#371): the application handles a key of its own
// while Titiq's split commit of この箸 is still writing. Until that call
// returns, nothing new starts in the field. Each case runs through the
// executor, so a request, a read or a write it starts would show.
@MainActor
struct ReentryTests {
    enum Row: CaseIterable {
        case key, modifier, mode, reedit, cursor, toolResult, registerWord, click, submit
    }

    private func event(_ row: Row, _ owner: Owner) -> Event.Kind {
        switch row {
        case .key: .key(owner, .character)
        case .modifier: .modifier(owner, .eisu)
        case .mode: .mode(owner, .fullKatakana)
        case .reedit: .reedit(owner)
        case .cursor: .cursor(owner)
        case .toolResult: .toolResult(owner, scriptedReply(commit: "箸"))
        case .registerWord: .registerWord(owner)
        case .click: .click(owner)
        case .submit: .submit(owner)
        }
    }

    // Only these move the text: a key and a click the application takes, and
    // a commit, which expires the undo of この as it always does.
    private func advances(_ row: Row) -> Bool { [.key, .click, .submit].contains(row) }

    // What Titiq may still do inside: answer, and open the word register
    // without reading the field.
    private static let quiet: [CoreRig.Action] = [.delegate, .external, .finish(.passThrough), .finish(.consumed)]

    private func split(_ rig: CoreRig, inside: @escaping CoreRig.Hook) throws {
        try rig.key(.character, scriptedReply("この箸"))
        rig.clearLog()
        rig.afterWrite = { driver in
            driver.afterWrite = nil
            driver.document.selection = 3..<4
            #expect(try driver.drive(.key(driver.owner, .character), reply: nil, then: nil) == .passThrough)
            try driver.document.replace("i", at: 3..<4)
            driver.document.selection = 4..<4
            try inside(driver)
        }
        try rig.key(.character, scriptedReply("箸", commit: "この"))
    }

    @Test(arguments: [false, true], Row.allCases)
    func nothingStartsInsideAnOlderCall(live: Bool, row: Row) throws {
        let rig = try CoreRig(live: live)
        var answer: Disposition?, actions: [CoreRig.Action] = [], writes = 0, moved = false
        try split(rig) { driver in
            let log = driver.log.count, written = driver.writes.count, revision = driver.core.revision
            answer = try driver.drive(event(row, driver.owner), reply: nil, then: nil)
            actions = Array(driver.log.dropFirst(log))
            writes = driver.writes.count - written
            moved = driver.core.revision != revision
        }
        #expect(answer == ([.key, .modifier].contains(row) ? .passThrough : nil))
        #expect(actions.allSatisfy(Self.quiet.contains), "\(actions)")
        #expect(writes == 0)
        #expect(moved == advances(row))
        if row == .registerWord { #expect(rig.launches == [.init(tool: .wordRegister, selection: nil)]) }
        #expect(rig.document.text == "前このi")
        #expect(rig.document.mark == nil)
    }

    // The interruption resets the server. A key during that reset is the
    // application's too, not a new conversion.
    @Test(arguments: [false, true])
    func aKeyDuringTheResetIsTheApplications(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("この箸"))
        var answer: Disposition?, reset = false, keys = 0
        rig.afterWrite = { driver in
            driver.afterWrite = nil
            // The first send after this is the reset of the interruption.
            driver.duringSend = { inner in
                guard case .resetContext? = inner.requests.last?.kind else { return }
                reset = true
                let sent = inner.requests.count
                answer = try inner.drive(.key(inner.owner, .character), reply: nil, then: nil)
                keys = inner.requests.count - sent
            }
            driver.document.selection = 3..<4
            _ = try driver.drive(.key(driver.owner, .character), reply: nil, then: nil)
        }
        try rig.key(.character, scriptedReply("箸", commit: "この"))
        try #require(reset)
        #expect(answer == .passThrough)
        #expect(keys == 0)
    }

    // Leaving and entering the same field does not end the older call, as
    // the old controller kept insertingEdit_. Another field is not blocked.
    @Test(arguments: [false, true], [false, true])
    func aNewActivationKeepsOnlyTheSameFieldBlocked(live: Bool, sameField: Bool) throws {
        let rig = try CoreRig(live: live)
        let first = rig.document
        let other = FakeDocument("別")
        var answer: Disposition?
        try split(rig) { driver in
            try driver.deactivate()
            try driver.activate(sameField ? first : other)
            driver.clearLog()
            answer = try driver.drive(.key(driver.owner, .character), reply: sameField ? nil : scriptedReply("あ"),
                                      then: nil)
        }
        if sameField {
            #expect(answer == .passThrough)
            #expect(first.text == "前このi")
            // The older call has returned: the record is gone with it.
            try rig.key(.character, scriptedReply("あ"))
            #expect(first.mark != nil)
        } else {
            #expect(answer == .consumed)
            #expect(other.mark != nil)
        }
    }

    // A click during the commit of はし, with its suggestions shown and its
    // correction pending, leaves the mark to be proven again. The list and
    // the correction end there, and the window is hidden at once, not at the
    // next key. A second click inside the call shows nothing (#237, #371).
    @Test(arguments: [false, true])
    func aClickInsideACommitEndsTheListAndTheCorrection(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, Reply(TitiqPendingSuggestion(1, 7, false, live)))
        try #require(rig.display.page != nil && rig.core.currentReservation != nil)
        var first: [CoreRig.Action] = [], second: [CoreRig.Action] = [], expired = false
        rig.afterWrite = { driver in
            driver.afterWrite = nil
            var log = driver.log.count
            try driver.notify(.click(driver.owner))
            first = Array(driver.log.dropFirst(log))
            expired = driver.core.currentReservation == nil && driver.display.page == nil
            log = driver.log.count
            try driver.notify(.click(driver.owner))
            second = Array(driver.log.dropFirst(log))
        }
        try rig.key(.return, scriptedReply(commit: "はし"))
        #expect(first.filter { $0 == .hide }.count == 1, "\(first)")
        #expect(first.allSatisfy((Self.quiet + [.hide]).contains), "\(first)")
        #expect(expired)
        #expect(second.allSatisfy(Self.quiet.contains), "\(second)")
        #expect(!rig.log.contains(.correct))
    }

    // A key interrupts the commit of にほん: the mark stays, to be proven
    // again. Inside the call a commit IMK asks for would otherwise read the
    // field and send it; it only expires the undo.
    @Test(arguments: [false, true])
    func aCommitOfTheRecoveredMarkWaitsForTheOlderCall(live: Bool) throws {
        let rig = try CoreRig(live: live)
        if !live { try rig.key(.character, scriptedReply("にほん")) }
        try rig.key(live ? .character : .space, scriptedReply("にほん"))
        var actions: [CoreRig.Action] = [], recovering = false
        rig.afterWrite = { driver in
            driver.afterWrite = nil
            #expect(try driver.drive(.key(driver.owner, .character), reply: nil, then: nil) == .passThrough)
            recovering = driver.core.phase.isRecovering
            let log = driver.log.count
            try driver.notify(.submit(driver.owner))
            actions = Array(driver.log.dropFirst(log))
        }
        try rig.key(.return, scriptedReply(commit: "日本"))
        try #require(recovering)
        #expect(actions.allSatisfy(Self.quiet.contains), "\(actions)")
    }

    // The older call has returned: the first key converts again.
    @Test(arguments: [false, true])
    func theFirstKeyAfterTheOlderCallConverts(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try split(rig) { _ in }
        try rig.key(.character, scriptedReply("あ"))
        #expect(rig.document.text == "前このiあ")
        #expect(rig.document.mark == 4..<5)
    }
}
