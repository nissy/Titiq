// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
import TitiqReplyFixture
@testable import TitiqInput

// A key that overtakes the conversion of a selection (#400), and a tool's
// text over a mark (#402): the session's reading must not follow the key to
// a place it was not read from.
@MainActor
struct OvertakenSelectionTests {
    enum Moment: CaseIterable { case sending, comparing, writing }
    enum Change: CaseIterable { case none, moved, retyped, protected }

    private func reconvert(_ rig: CoreRig, at moment: Moment, _ event: @escaping CoreRig.Hook) throws {
        switch moment {
        case .sending: rig.duringSend = event
        case .comparing: rig.beforeHostCall = event
        case .writing: rig.beforeWrite = event
        }
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("きょう"))
    }

    private func make(_ change: Change, _ document: FakeDocument) throws {
        switch change {
        case .none: break
        case .moved: document.selection = 4..<4
        case .retyped:
            try document.replace("明日", at: 1..<3)
            document.selection = 1..<3
        case .protected: document.secure = true
        }
    }

    private func expected(_ change: Change) -> String {
        switch change {
        case .none: "前きょうう後"
        // A change of protection ends the conversion. The key is not typed
        // over the text chosen.
        case .protected: "前今日後"
        case .moved: "前今日後う"
        // As any key typed over a selection.
        case .retyped: "前う後"
        }
    }

    @Test(arguments: [false, true], Moment.allCases)
    func theKeyFollowsTheReadingOnlyWhereItWasRead(live: Bool, moment: Moment) throws {
        for change in Change.allCases {
            let rig = try CoreRig(FakeDocument("前今日後", selection: 1..<3), live: live)
            rig.clearLog()
            try reconvert(rig, at: moment) { driver in
                try make(change, driver.document)
                try driver.press(.text("う"), character: "u")
            }
            let document = rig.document
            #expect(document.text == expected(change), "\(change) \(rig.log)")
            let marks = [Change.none: "きょうう", .moved: "う", .retyped: "う"]
            #expect(document.markedText == marks[change], "\(change)")
            #expect(rig.writes.count == (change == .protected ? 0 : 1) && document.protectedReads == 0, "\(change)")
            #expect(rig.log.filter { $0 == .reset }.count == (change == .none ? 0 : 1), "\(change)")
            document.secure = false
            // The text chosen is still selected: Return would be the field's.
            if change == .protected { continue }
            try rig.press(.enter)
            #expect(document.text == expected(change) && document.mark == nil, "\(change)")
        }
    }

    // Once the write has begun the reading is in the field: the key goes on.
    @Test(arguments: [false, true])
    func aKeyAfterTheWriteGoesOnInTheMark(live: Bool) throws {
        let rig = try CoreRig(FakeDocument("前今日後", selection: 1..<3), live: live)
        rig.clearLog()
        rig.afterWrite = { try $0.press(.text("う"), character: "u") }
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("きょう"))
        #expect(rig.document.text == "前きょうう後" && rig.document.markedText == "きょうう", "\(rig.log)")
        #expect(!rig.log.contains(.reset))
    }

    // The same change after the key was compared, before its own answer is.
    @Test(arguments: [false, true], [Change.none, .moved])
    func aChangeWhileTheKeyIsSentTypesItAnew(live: Bool, change: Change) throws {
        let rig = try CoreRig(FakeDocument("前今日後", selection: 1..<3), live: live)
        try reconvert(rig, at: .comparing) { driver in
            driver.duringSend = { try make(change, $0.document) }
            try driver.press(.text("う"), character: "u")
        }
        #expect(rig.document.text == expected(change), "\(rig.log)")
    }

    // A second key overtakes the first before it is sent: the session is
    // still ahead of the field, and that is not forgotten.
    @Test(arguments: [false, true], [false, true])
    func aSecondKeyIsComparedToo(live: Bool, observing: Bool) throws {
        for change in [Change.none, .moved] {
            let rig = try CoreRig(FakeDocument("前今日後", selection: 1..<3), live: live)
            try reconvert(rig, at: .comparing) { driver in
                let event: CoreRig.Hook = { inner in
                    try make(change, inner.document)
                    try inner.press(.text("う"), character: "u")
                }
                if observing { driver.duringObservation = event } else { driver.beforeHostCall = event }
                try driver.press(.text("い"), character: "i")
            }
            #expect(rig.document.text == expected(change), "\(change) \(rig.log)")
        }
    }

    // Return commits the selection once. A character received while it is
    // being committed starts a new mark after the word (#408).
    @Test(arguments: [false, true], Moment.allCases)
    func aKeyDoesNotOvertakeACommitOfTheSelection(live: Bool, moment: Moment) throws {
        for nested in [false, true] {
            let rig = try CoreRig(FakeDocument("前今日後", selection: 1..<3), live: live)
            rig.clearLog()
            var inner: Disposition?
            let event: CoreRig.Hook = { inner = try $0.press(.text("う"), character: "u") }
            try reconvert(rig, at: .comparing) { driver in
                if nested {
                    switch moment {
                    case .sending: driver.duringSend = event
                    case .comparing: driver.duringSend = { $0.beforeHostCall = event }
                    case .writing: driver.beforeWrite = event
                    }
                }
                let answer = try driver.press(.enter)
                #expect(answer == .consumed)
            }
            if !nested { try event(rig) }
            #expect(inner == .consumed && !rig.log.contains(.delegate))
            #expect(rig.document.text == "前きょうう後" && rig.document.markedText == "う")
            #expect(rig.log.filter { $0 == .commit }.count == 1 && rig.session.commits == 1)
            try rig.press(.text("え"), character: "e")
            try rig.press(.enter)
            #expect(rig.document.text == "前きょううえ後" && rig.document.mark == nil)
            #expect(rig.session.commits == 2 && rig.session.reading.isEmpty)
        }
    }

    @Test(arguments: [false, true], [Change.moved, .retyped, .protected])
    func aChangedSelectionCannotReceiveTheWaitingCharacter(live: Bool, change: Change) throws {
        let doc = FakeDocument("前今日後", selection: 1..<3)
        let rig = try CoreRig(doc, live: live)
        var changed = false
        try reconvert(rig, at: .comparing) { driver in
            driver.beforeWrite = { committing in
                let inner = try committing.press(.text("う"), character: "u")
                #expect(inner == .consumed)
                try make(change, doc)
                changed = true
            }
            try driver.press(.enter)
        }
        try #require(changed)
        #expect(doc.text == (change == .retyped ? "前明日後" : "前今日後") && doc.mark == nil)
        #expect(doc.protectedReads == 0 && !rig.log.contains(.delegate))
    }

    // Leaving, or a click, before the key is sent: the reading is dropped.
    enum Waiting: CaseIterable { case observing, comparing, proposing }

    @Test(arguments: [false, true], Waiting.allCases)
    func leavingBeforeTheKeyIsSentDropsTheReading(live: Bool, waiting: Waiting) throws {
        for clicks in [false, true] { try leave(live, waiting, clicks: clicks) }
    }

    private func leave(_ live: Bool, _ waiting: Waiting, clicks: Bool) throws {
        let rig = try CoreRig(FakeDocument("前今日後", selection: 1..<3), live: live)
        try reconvert(rig, at: .comparing) { driver in
            let event: CoreRig.Hook = { try $0.notify(clicks ? .click($0.owner) : .deactivate($0.owner)) }
            switch waiting {
            case .observing: driver.duringObservation = event
            case .comparing: driver.beforeHostCall = event
            case .proposing: driver.beforeSend = event
            }
            try driver.press(.text("い"), character: "i")
        }
        let document = rig.document
        if !clicks { try rig.activate(document) }
        document.selection = 4..<4
        try rig.press(.text("う"), character: "u")
        #expect(document.text == "前今日後う" && document.markedText == "う", "\(rig.log)")
    }

    // Text that only normalizes to the one converted is another text.
    @Test(arguments: [false, true])
    func aLookAlikeIsAnotherText(live: Bool) throws {
        let rig = try CoreRig(FakeDocument("前\u{212B}後", selection: 1..<2), live: live)
        try reconvert(rig, at: .comparing) { driver in
            try driver.document.replace("\u{C5}", at: 1..<2)
            driver.document.selection = 1..<2
            try driver.press(.text("う"), character: "u")
        }
        #expect(rig.document.text == "前う後" && rig.document.markedText == "う", "\(rig.log)")
    }

    // Protection starts and another text is selected: that one is not read.
    // The field may have been protected from the start.
    @Test(arguments: [false, true], [false, true])
    func anotherSelectionIsNotReadUnderProtection(live: Bool, fromTheStart: Bool) throws {
        let rig = try CoreRig(FakeDocument("前今日後秘密", selection: 1..<3), live: live)
        rig.document.secure = fromTheStart
        try reconvert(rig, at: .comparing) { driver in
            driver.document.secure = true
            driver.document.selection = 4..<6
            try driver.press(.text("う"), character: "u")
        }
        let chosen = try #require(DocumentRange(location: 1, length: 2))
        #expect(rig.document.protectedReadSpans.allSatisfy { $0 == chosen }, "\(rig.document.protectedReadSpans)")
        #expect(rig.document.text == (fromTheStart ? "前今日後う" : "前今日後秘密"), "\(rig.log)")
    }

    // The write of the key is refused though the selection did not move: the
    // key is lost (#408) rather than typed over the text chosen.
    @Test(arguments: [false, true], [false, true])
    func aRefusedWriteLeavesTheChosenText(live: Bool, protects: Bool) throws {
        let rig = try CoreRig(FakeDocument("前今日後", selection: 1..<3), live: live)
        try reconvert(rig, at: .comparing) { driver in
            driver.beforeWrite = { inner in
                if protects { inner.document.secure = true } else { try inner.notify(.submit(inner.owner)) }
            }
            try driver.press(.text("う"), character: "u")
        }
        #expect(rig.document.text == "前今日後" && rig.document.mark == nil && rig.session.reading.isEmpty, "\(rig.log)")
    }

    // Only a key that overtook the conversion is typed again, not the one
    // that asked for it, and it is typed even if the reset fails.
    @Test(arguments: [false, true])
    func theKeyThatAskedIsNotSentAgain(live: Bool) throws {
        let rig = try CoreRig(FakeDocument("前今日後", selection: 1..<3), live: live)
        rig.clearLog()
        rig.beforeHostCall = { $0.document.selection = 4..<4 }
        let command = try #require(Reply(TitiqImmediateReply(true)).callback)
        try rig.key(.other, scriptedReply(callback: command, live: live), then: scriptedReply("きょう", live: live))
        #expect(rig.document.text == "前今日後" && rig.document.mark == nil)
        let counts = [CoreRig.Action.key, .reset].map { action in rig.log.filter { $0 == action }.count }
        #expect(counts == [1, 1], "\(rig.log)")
    }

    // A reset that fails has still dropped the reading: the key is typed.
    @Test(arguments: [false, true])
    func theKeyIsTypedEvenIfTheResetFails(live: Bool) throws {
        let rig = try CoreRig(FakeDocument("前今日後", selection: 1..<3), live: live)
        try reconvert(rig, at: .comparing) { driver in
            driver.document.selection = 4..<4
            driver.converter.resetSucceeds = false
            try driver.press(.text("う"), character: "u")
        }
        #expect(rig.document.text == "前今日後う" && rig.document.markedText == "う", "\(rig.log)")
    }

    // Kana starts nothing from the reading: it is dropped with no text lost.
    @Test(arguments: [false, true])
    func kanaLeavesTheSelection(live: Bool) throws {
        let rig = try CoreRig(FakeDocument("前今日後", selection: 1..<3), live: live)
        try reconvert(rig, at: .comparing) { try $0.press(.kana) }
        #expect(rig.document.text == "前今日後" && rig.document.mark == nil && rig.session.reading.isEmpty)
    }

    // #402. Without a mark the session has nothing to drop.
    @Test(arguments: [false, true], [false, true])
    func aToolsTextLeavesNoReadingBehind(live: Bool, marked: Bool) throws {
        let rig = try CoreRig(live: live)
        if marked { try rig.press(.text("かり")) }
        rig.clearLog()
        try rig.notify(.toolResult(rig.owner, scriptedReply(commit: "日本", consumed: nil)))
        #expect(rig.document.text == "前日本後" && rig.document.mark == nil)
        #expect(rig.log.filter { $0 == .reset }.count == (marked ? 1 : 0))
        try rig.press(.text("う"), character: "u")
        #expect(rig.document.text == "前日本う後" && rig.document.markedText == "う")
    }

    // A mode that lasts only as long as the mark ends with it.
    @Test(arguments: [false, true])
    func aToolsTextEndsTheModeOfTheMark(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        try rig.notify(.mode(rig.owner, .halfASCII))
        try #require(rig.core.mode == .halfASCII && rig.document.mark != nil)
        try rig.notify(.toolResult(rig.owner, scriptedReply(commit: "日本", consumed: nil)))
        #expect(rig.document.text == "前日本後" && rig.core.mode == .direct, "\(rig.log)")
    }
}
