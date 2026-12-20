// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// Between a converter's answer and its write the session has gone on and the
// field has not. A click or a departure there must leave the text the field
// shows, and the next key must not take it or repeat it (#399).
@MainActor
struct UnwrittenReplyTests {
    // Each way an answer reaches the field, and where the event falls.
    enum Answer: CaseIterable {
        // Just before the write.
        case hostCommit, directMode, enter, blockedSplit, tool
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

    // The control: with no event the answer is written, once, and no session
    // is reset but the one a blocked split ends.
    @Test(arguments: [false, true], Answer.allCases)
    func anAnswerLeftAloneIsWrittenOnce(live: Bool, answer: Answer) throws {
        let rig = try CoreRig(field(answer), live: live)
        if answer != .reconversion { try rig.press(.text("かり")) }
        rig.clearLog()
        try give(answer, rig) { _ in }
        let text = switch answer {
        case .hostCommit, .directMode, .enter, .blockedSplit, .sentEnter, .pageThenCommit: "前かり後"
        case .tool: "前日本後"
        case .sentKey: "前かりい後"
        case .pageThenMark: "前仮後"
        case .reconversion: "前きょう後"
        }
        #expect(rig.document.text == text)
        #expect(rig.writes.count == 1)
        #expect(rig.log.filter { $0 == .reset }.count == (answer == .blockedSplit ? 1 : 0))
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

    // Only these change the session: a reply to any other leaves nothing
    // for a departure to undo.
    @Test func aProbeAPreviewAndAResetLeaveTheSession() {
        let reading: [Request.Kind] = [.testKey, .resetContext, .prepareUndo(1)]
        let changing: [Request.Kind] = [.key, .submit, .toggleKana, .commitRaw, .turnOn(.hiragana), .turnOff,
                                        .mode(.hiragana), .undo(1)]
        #expect(reading.filter { $0.changesSession }.isEmpty)
        #expect(changing.filter { !$0.changesSession }.isEmpty)
    }
}
