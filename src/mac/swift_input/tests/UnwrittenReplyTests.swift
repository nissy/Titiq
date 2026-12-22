// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
import TitiqReplyFixture
@testable import TitiqInput

// Between a converter's answer and its write the session has gone on and the
// field has not. A click or a departure there must leave the text the field
// shows, and the next key must not take it or repeat it (#399).
@MainActor
struct UnwrittenReplyTests {
    // Each way an answer reaches the field, and where the event falls.
    enum Answer: CaseIterable {
        // Just before the write.
        case hostCommit, directMode, emptied, enter, blockedSplit, tool
        // While the request is with the converter.
        case sentKey, sentEnter
        // As the page the answer names is to open.
        case pageThenCommit, pageThenMark
        // As the selection is compared with the one converted.
        case reconversion
    }
    enum Interruption: CaseIterable { case click, sameField, otherField }

    private func field(_ answer: Answer) -> FakeDocument {
        answer == .reconversion ? FakeDocument("前今日後", selection: 1..<3) : FakeDocument()
    }

    private func give(_ answer: Answer, _ rig: CoreRig, during event: @escaping CoreRig.Hook) throws {
        switch answer {
        case .hostCommit:
            rig.beforeWrite = event
            try rig.notify(.submit(rig.owner), reply: scriptedReply(commit: "かり"))
        case .directMode:
            rig.beforeWrite = event
            rig.converter.nextModeReply = scriptedReply(commit: "かり", mode: .direct)
            try rig.notify(.mode(rig.owner, .direct))
        case .emptied:
            // The answer has no text: the mark is to be taken away.
            rig.beforeWrite = event
            try rig.notify(.mode(rig.owner, .direct))
        case .enter:
            rig.beforeWrite = event
            try rig.press(.enter)
        case .blockedSplit:
            // Protection that starts meanwhile commits both parts at once.
            rig.duringSend = { $0.document.secure = true }
            rig.beforeWrite = event
            try rig.key(.directCommand, scriptedReply("り", commit: "か"))
        case .tool:
            // The session still holds the reading the tool's text replaces.
            rig.beforeWrite = event
            try rig.notify(.toolResult(rig.owner, scriptedReply(commit: "日本", consumed: nil)))
        case .sentKey:
            rig.duringSend = event
            try rig.press(.text("い"), character: "i")
        case .sentEnter:
            rig.duringSend = event
            try rig.press(.enter)
        case .pageThenCommit, .pageThenMark:
            rig.beforeHostCall = event
            var reply = answer == .pageThenCommit ? scriptedReply(commit: "かり") : scriptedReply("仮")
            reply.url = "https://example.test/"
            try rig.key(.other, reply)
        case .reconversion:
            rig.beforeHostCall = event
            try rig.notify(.reedit(rig.owner), reply: scriptedReply("きょう"))
        }
    }

    private func interrupt(_ rig: CoreRig, _ interruption: Interruption) throws {
        switch interruption {
        case .click: try rig.notify(.click(rig.owner))
        case .sameField, .otherField: try rig.notify(.deactivate(rig.owner))
        }
    }

    // Back to typing: in this field, if it was left, and in Hiragana.
    private func resume(_ field: FakeDocument, _ rig: CoreRig) throws {
        if !rig.core.active { try rig.activate(field) }
        if rig.core.mode == .direct { try rig.notify(.mode(rig.owner, .hiragana)) }
    }

    @Test(arguments: [false, true], Answer.allCases)
    func anInterruptedAnswerKeepsTheTextShown(live: Bool, answer: Answer) throws {
        for interruption in Interruption.allCases {
            let document = field(answer), other = FakeDocument("左右", selection: 1..<1)
            let rig = try CoreRig(document, live: live)
            if answer != .reconversion { try rig.press(.text("かり")) }
            let shown = document.text
            rig.clearLog()
            try give(answer, rig) { try interrupt($0, interruption) }
            #expect(document.text == shown && rig.writes.isEmpty, "\(interruption)")
            document.secure = false
            if interruption == .otherField {
                try resume(other, rig)
                try rig.press(.text("え"), character: "e")
                #expect(other.text == "左え右", "\(interruption)")
                try rig.notify(.deactivate(rig.owner))
            }
            try resume(document, rig)
            // The session holds nothing the field does not show.
            #expect(rig.session.reading.isEmpty, "\(interruption)")
            try rig.press(.text("う"), character: "u")
            // The converted selection is still selected here: the key takes it.
            #expect(document.text == (answer == .reconversion ? "前う後" : "前かりう後"), "\(interruption)")
            #expect(document.markedText == "う", "\(interruption)")
        }
    }

    // A key overtakes the answer: the text shown ends, once, and the key is
    // typed after it (#258). The reconverted selection is #400.
    @Test(arguments: [false, true], Answer.allCases.filter {
        ![.sentKey, .sentEnter, .reconversion, .tool].contains($0)
    })
    func aKeyThatOvertakesAnAnswerFollowsTheText(live: Bool, answer: Answer) throws {
        let rig = try CoreRig(field(answer), live: live)
        try rig.press(.text("かり"))
        rig.clearLog()
        var inner: Disposition?
        try give(answer, rig) { inner = try $0.press(.text("う"), character: "u") }
        // Direct input has begun: the application types the key itself.
        let direct = answer == .directMode || answer == .emptied
        #expect(inner == (direct ? .passThrough : .consumed))
        #expect(rig.document.text == (direct ? "前かりu後" : "前かりう後"))
        #expect(rig.document.markedText == (direct ? nil : "う"))
        #expect(rig.writes.count == (direct ? 1 : 2) && rig.log.filter { $0 == .reset }.count == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func typingFollowsTheToolResultOnce(live: Bool, nested: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        rig.clearLog()
        var inner: Disposition?
        let typeU: CoreRig.Hook = { inner = try $0.press(.text("う"), character: "u") }
        try give(.tool, rig) { driver in
            if nested { try typeU(driver) }
        }
        if !nested { try typeU(rig) }
        #expect(inner == .consumed && !rig.log.contains(.delegate))
        #expect(rig.document.text == "前日本う後" && rig.document.markedText == "う")
        #expect(rig.writes.count == 2 && rig.log.filter { $0 == .reset }.count == 1)
        #expect(rig.log.filter { $0 == .key }.count == 1)
        try rig.press(.text("え"), character: "e")
        try rig.press(.enter)
        #expect(rig.document.text == "前日本うえ後" && rig.document.mark == nil)
    }

    @Test(arguments: [false, true])
    func aKeyWaitingForAToolResultCannotFollowFocus(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let other = FakeDocument("左右", selection: 1..<1)
        try rig.press(.text("かり"))
        rig.clearLog()
        try give(.tool, rig) { driver in
            let inner = try driver.press(.text("う"), character: "u")
            #expect(inner == .consumed)
            try driver.activate(other)
        }
        #expect(rig.document === other && other.text == "左右" && other.mark == nil)
        try rig.press(.text("え"), character: "e")
        try rig.press(.enter)
        #expect(other.text == "左え右" && other.mark == nil)
    }

    // The control: with no event the answer is written, once, and no session
    // is reset but for a blocked split and for the mark a tool's text replaced.
    @Test(arguments: [false, true], Answer.allCases)
    func anAnswerLeftAloneIsWrittenOnce(live: Bool, answer: Answer) throws {
        let rig = try CoreRig(field(answer), live: live)
        if answer != .reconversion { try rig.press(.text("かり")) }
        rig.clearLog()
        try give(answer, rig) { _ in }
        let text = switch answer {
        case .hostCommit, .directMode, .enter, .blockedSplit, .sentEnter, .pageThenCommit: "前かり後"
        case .emptied: "前後"
        case .tool: "前日本後"
        case .sentKey: "前かりい後"
        case .pageThenMark: "前仮後"
        case .reconversion: "前きょう後"
        }
        #expect(rig.document.text == text)
        #expect(rig.writes.count == 1)
        #expect(rig.log.filter { $0 == .reset }.count == ([.blockedSplit, .tool].contains(answer) ? 1 : 0))
    }

    // The field showed another word for an undo's preview: that word is
    // committed. The session knows nothing of the preview, so a click before
    // that write resets it, and the next key commits the word first.
    @Test(arguments: [false, true], [false, true])
    func anInterruptedRollbackKeepsTheWord(live: Bool, clicked: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("日本"))
        try rig.press(.enter)
        rig.clearLog()
        rig.afterWrite = { driver in
            try driver.document.replace("日本語", at: 1..<4, cursor: 3..<3)
            if clicked { driver.beforeWrite = { try $0.notify(.click($0.owner)) } }
        }
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("にほん", deletion: .init(offset: -2, length: 2)))
        #expect(!rig.log.contains { if case .undo = $0 { true } else { false } })
        #expect(rig.document.text == "前日本語後" && (rig.document.mark == nil) == !clicked)
        #expect(rig.log.filter { $0 == .reset }.count == (clicked ? 1 : 0))
        try rig.press(.text("う"), character: "u")
        #expect(rig.document.text == "前日本語う後" && rig.document.markedText == "う")
    }

    // A whole commit in place of a split ends with a reset. An event inside
    // the write retires the operation that owed it: the rest must not stay in
    // the session to be written once more.
    @Test(arguments: [false, true], [false, true])
    func anEventInsideTheWriteStillResets(live: Bool, returned: Bool) throws {
        for interruption in [Interruption.click, .sameField] {
            let rig = try CoreRig(live: live)
            try rig.press(.text("かり"))
            rig.clearLog()
            rig.duringSend = { $0.document.secure = true }
            let event: CoreRig.Hook = { try interrupt($0, interruption) }
            if returned { rig.afterWrite = event } else { rig.duringWrite = event }
            try rig.key(.directCommand, scriptedReply("り", commit: "か"))
            rig.document.secure = false
            try resume(rig.document, rig)
            #expect(rig.document.text == "前かり後" && rig.session.reading.isEmpty, "\(interruption)")
            #expect(rig.log.filter { $0 == .reset }.count == 1, "\(interruption)")
            try rig.press(.text("う"), character: "u")
            #expect(rig.document.text == "前かりう後" && rig.document.markedText == "う", "\(interruption)")
        }
    }

    // An undo the converter asks for and one the user starts preview alike: a
    // click or a departure resets nothing, and a key goes on as a new one.
    @Test(arguments: [false, true], [false, true])
    func anInterruptedPreviewOwesNothing(live: Bool, asked: Bool) throws {
        let command = try #require(Reply(TitiqImmediateReply(false)).callback)
        let preview = scriptedReply("にほん", deletion: .init(offset: -2, length: 2))
        let events: [CoreRig.Hook] = [
            { try $0.notify(.click($0.owner)) }, { try $0.notify(.deactivate($0.owner)) },
            { driver in
                let answer = try driver.press(.text("う"), character: "u")
                #expect(answer == .consumed)
            }
        ]
        for (index, event) in events.enumerated() {
            let rig = try CoreRig(live: live)
            try rig.press(.text("日本"))
            try rig.press(.enter)
            rig.clearLog()
            rig.beforeWrite = event
            if asked {
                try rig.key(.other, scriptedReply(callback: command), then: preview)
            } else {
                try rig.notify(.reedit(rig.owner), reply: preview)
            }
            // A reset left for later would run as the field comes back.
            if !rig.core.active { try rig.activate(rig.document) }
            #expect(!rig.log.contains(.reset), "\(index)")
            #expect(rig.document.text == (index == 2 ? "前日本う後" : "前日本後"), "\(index)")
        }
    }

    // Only these change the session: a reply to any other leaves nothing
    // for a departure to undo.
    @Test func aProbeAPreviewAndAResetLeaveTheSession() throws {
        let command = try #require(Reply(TitiqImmediateReply(false)).callback)
        let first = try #require(DocumentRange(location: 0, length: 1))
        let selected = try #require(SelectedText(range: first, text: "今"))
        let row = CandidateAction(list: ListID(1), kind: .submit, category: .conversion, id: 1, value: "今")
        let reading: [Request.Kind] = [.testKey, .resetContext, .prepareUndo(1)]
        let changing: [Request.Kind] = [.key, .submit, .toggleKana, .commitRaw, .turnOn(.hiragana), .turnOff,
                                        .mode(.hiragana), .undo(1), .correct(command), .callback(command),
                                        .candidate(row), .reconvert(selected)]
        #expect(reading.filter { $0.changesSession }.isEmpty)
        #expect(changing.filter { !$0.changesSession }.isEmpty)
    }
}

// An interruption before the converter forgets its first, invisible
// character must not carry that character into the next edit (#408).
extension InitialCharacterTests {
    enum ResetCause: CaseIterable { case fourthKey, clickBeforeWrite, clickDuringObservation }

    @Test(arguments: [false, true], ResetCause.allCases)
    func interruptingAnotherResetStartsFresh(live: Bool, cause: ResetCause) throws {
        let rig = try CoreRig(live: live)
        var last: Disposition?
        let interrupt: CoreRig.Hook = { resetting in
            resetting.document.selection = 2..<2
            last = try resetting.press(.text("え"), character: "e")
        }
        let click: CoreRig.Hook = { driver in
            driver.beforeSend = interrupt
            try driver.notify(.click(driver.owner))
        }
        rig.beforeWrite = { driver in
            switch cause {
            case .fourthKey:
                driver.duringSend = { inner in
                    inner.beforeSend = { resetting in
                        resetting.beforeSend = interrupt
                        try resetting.press(.text("う"), character: "u")
                    }
                }
                try driver.key(.character, scriptedReply(consumed: false), character: "i")
            case .clickBeforeWrite:
                try click(driver)
            case .clickDuringObservation:
                driver.duringObservation = click
                try driver.press(.text("い"), character: "i")
            }
        }
        try rig.press(.text("か"), character: "k")
        try #require(last == .consumed)
        #expect(rig.document.text == "前後え" && rig.document.markedText == "え")
        #expect(rig.writes.count == 1)
        try rig.press(.enter)
        #expect(rig.document.text == "前後え" && rig.document.mark == nil)
    }

    // The last selection callback already has its answer. Move in the
    // preceding mark query, after the reset and before selection is read.
    @Test(arguments: [false, true])
    func movementInTheFinalCheckStopsDelegation(live: Bool) throws {
        let rig = try CoreRig(live: live)
        var moved = false
        var second: Disposition?
        rig.beforeWrite = { driver in
            driver.duringSend = { inner in
                inner.duringSend = { resetting in
                    resetting.duringObservation = { checking in
                        #expect(checking.core.checkingDelegation && moved)
                    }
                    let document = resetting.document
                    document.onMarkRead = { [unowned document] in
                        document.onMarkRead = nil
                        document.selection = 2..<2
                        moved = true
                    }
                }
            }
            second = try driver.key(.character, scriptedReply(consumed: false), character: "i")
        }
        try rig.press(.text("か"), character: "k")
        try #require(moved && second == .consumed)
        #expect(rig.document.text == "前後" && rig.document.mark == nil)
        try rig.press(.text("う"), character: "u")
        try rig.press(.enter)
        #expect(rig.document.text == "前後う" && rig.document.mark == nil)
    }
}

extension UnwrittenReplyTests {
    enum WaitingMoment: CaseIterable { case beforeSend, duringSend, beforeWrite }
    private func arm(_ moment: WaitingMoment, _ change: @escaping CoreRig.Hook) -> CoreRig.Hook {
        { driver in
            switch moment {
            case .beforeSend: driver.beforeSend = change
            case .duringSend: driver.duringSend = change
            case .beforeWrite: driver.beforeWrite = change
            }
        }
    }
    @Test(arguments: [false, true], WaitingMoment.allCases)
    func waitingCharacterCannotFollowAChange(live: Bool, moment: WaitingMoment) throws {
        for tool in [false, true] {
            for protects in [false, true] {
                let rig = try CoreRig(live: live)
                try rig.press(.text("かり"))
                let doc = rig.document
                let text = tool ? "前日本後" : "前かりい後"
                var changed = false
                let change: CoreRig.Hook = { _ in
                    try #require(doc.text == text && doc.markedText == (tool ? nil : "い"))
                    changed = true
                    if protects { doc.secure = true } else { doc.selection = doc.length..<doc.length }
                }
                let ready = arm(moment, change)
                rig.afterWrite = { driver in
                    if tool { driver.duringSend = ready } else { driver.afterWrite = ready }
                }
                let typeU: CoreRig.Hook = { driver in
                    let answer = try driver.press(.text("う"), character: "u")
                    #expect(answer == .consumed)
                }
                if tool {
                    try give(.tool, rig, during: typeU)
                } else {
                    rig.beforeWrite = typeU
                    let reply = scriptedReply("い", commit: "かり", live: live, replayKeyAfterCommit: true)
                    let answer = try rig.key(.character, reply, character: "i")
                    #expect(answer == .consumed)
                }
                try #require(changed)
                #expect(doc.text == text && doc.protectedReads == 0 && !rig.log.contains(.delegate))
                #expect(!rig.log.contains(.finish(.passThrough)))
            }
        }
    }
}
