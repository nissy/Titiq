// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import AppKit
import Carbon
import Testing
import TitiqBridge
@testable import TitiqInput

// While one mark holds a committed part with the rest, no key that would
// replace the mark reaches the application, whatever the moment (#226).
@MainActor
struct HeldKeyTests: CombinedCommitFixture, SplitFixture {
    enum Press: CaseIterable, Sendable {
        case letter, option, keypadZero, space, enter, delete, bareSpace, bareReturn, bareDelete, bareForwardDelete

        var fieldKey: KeyKind {
            switch self {
            case .letter, .option, .keypadZero: .character
            case .space, .bareSpace: .space
            case .enter, .bareReturn: .return
            case .delete, .bareDelete, .bareForwardDelete: .delete
            }
        }
        var literal: String? {
            switch self {
            case .option: nil
            case .letter: "a"
            case .keypadZero: "0"
            case .space: " "
            case .enter: "\r"
            case .delete: "\u{7f}"
            case .bareSpace, .bareReturn, .bareDelete, .bareForwardDelete: ""
            }
        }
    }
    // Fields in which Ctrl+N keeps the committed part in the mark.
    nonisolated static let fields: [Field] = [.office, .secure, .evernote, .webkit]

    private func fieldKey(_ code: Int, _ rig: CoreRig, flags: NSEvent.ModifierFlags = [],
                          text: String = "", sent: UInt64? = nil) throws -> Disposition? {
        final class Sink: NSObject, TitiqRendererSink {
            func receiveCandidate(_ action: TitiqCandidateAction, client: Any) {}
            func receiveToolResult(_ reply: TitiqKeyReply, client: Any) {}
        }
        let sink = Sink()
        let link = MozcLink(sink: sink)
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: UInt16(code))
        let down = try #require(event)
        return try rig.scripted([]) {
            rig.executor.press(rig.owner, rig.client(rig.document), time: sent, literal: down.characters,
                               physical: KeyKind.physical(down)) {
                let kind = link.classify(link.map(down, mode: rig.core.mode)) ?? .unmapped
                if code == kVK_ANSI_Keypad0, rig.core.mode == .hiragana { #expect(kind == .other) }
                return (kind, nil)
            }
        }
    }

    // Unused by the converter, where it is asked at all.
    private func press(_ press: Press, _ rig: CoreRig) throws -> Disposition? {
        rig.converter.replyIfKeySent = scriptedReply(consumed: false)
        defer { rig.converter.replyIfKeySent = nil }
        let answer: Disposition?
        switch press {
        case .keypadZero: return try keypadZero(rig)
        case .bareSpace: answer = try fieldKey(kVK_Space, rig)
        case .bareReturn: answer = try fieldKey(kVK_Return, rig)
        case .bareDelete: answer = try fieldKey(kVK_Delete, rig)
        case .bareForwardDelete: answer = try fieldKey(kVK_ForwardDelete, rig)
        default:
            answer = try rig.drive(.key(rig.owner, press.fieldKey), reply: nil, then: nil, literal: press.literal)
        }
        if answer == .passThrough {
            try rig.document.delegated(press.fieldKey, character: press.literal ?? "å")
        }
        return answer
    }

    private func held(_ field: Field, live: Bool) throws -> CoreRig {
        let rig = try converted(.clause, in: field, live: live)
        try split(rig, .clause, commits: 0)
        try #require(rig.document.markedText == "今日はいい天気" && rig.core.phase.mark?.held == 3)
        rig.clearLog()
        return rig
    }

    // EscapeCancelsOnlyTheRemainingClauseWithoutSelectionAccess of the old
    // input. The empty-character events are tested separately.
    @Test(arguments: [false, true], fields)
    func escapeCancelsOnlyTheRestAfterEveryUnusedKey(live: Bool, field: Field) throws {
        let rig = try held(field, live: live)
        let doc = rig.document
        let reads = (doc.selectedRangeReads, doc.textReads)
        for key in Press.allCases where key.literal != "" {
            #expect(try press(key, rig) == .consumed, "\(key)")
            #expect(doc.text == "前今日はいい天気後" && doc.markedText == "今日はいい天気", "\(key)")
            #expect(rig.writes.isEmpty && rig.core.phase.mark?.held == 3, "\(key)")
        }
        #expect(try rig.key(.escape, scriptedReply("", live: live)) == .consumed)
        #expect(doc.text == "前今日は後" && doc.mark == nil && doc.selection == 4..<4)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        if field == .office || field == .secure { #expect((doc.selectedRangeReads, doc.textReads) == reads) }
    }

    // ReentrantKeyCannotDisplaceTheHeldClauseOrItsRetry: the key comes inside
    // the write that begins to hold the part, or one that changes the rest.
    @Test(arguments: Press.allCases, [Field.office, .secure])
    func aKeyInsideAWriteCannotReplaceTheHeldPart(key: Press, field: Field) throws {
        for live in [false, true] {
            for updating in [false, true] {
                for before in [false, true] {
                    try interrupt(key, field, live: live, updating: updating, before: before)
                }
            }
        }
    }

    private func interrupt(_ key: Press, _ field: Field, live: Bool, updating: Bool, before: Bool) throws {
        let note: Comment = "live \(live) updating \(updating) before \(before)"
        let rig = updating ? try held(field, live: live) : try converted(.clause, in: field, live: live)
        let doc = rig.document
        let reads = (doc.selectedRangeReads, doc.textReads)
        var inner: Disposition?
        let nested: CoreRig.Hook = { driver in
            let text = doc.text
            let mark = doc.mark
            let selection = doc.selection
            let start = driver.log.count
            inner = try press(key, driver)
            let nestedActions = Array(driver.log.dropFirst(start))
            #expect(!nestedActions.contains(.key), note)
            #expect(!nestedActions.contains(.reset), note)
            #expect(doc.text == text && doc.mark == mark && doc.selection == selection, note)
        }
        if before { rig.duringWrite = nested } else { rig.afterWrite = nested }
        if updating {
            try rig.key(.space, scriptedReply("いい転機", live: live))
        } else {
            try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        }
        #expect(inner == .consumed, note)
        #expect(!rig.log.contains(.delegate), note)
        let shown = updating ? "今日はいい転機" : "今日はいい天気"
        #expect(doc.text == "前" + shown + "後", note)
        // Use the session reading left after the nested call. A scripted
        // complete word here could hide a reset or the loss of the suffix.
        #expect(try rig.press(.text("あ")) == .consumed, note)
        let expected = "前" + shown + "あ後"
        #expect(doc.text == expected && doc.selection == 9..<9, note)
        #expect(doc.mark == 1..<9 && !rig.log.contains(.commit), note)
        #expect(try rig.press(.enter) == .consumed, note)
        #expect(doc.text == expected && doc.mark == nil && doc.selection == 9..<9, note)
        #expect(rig.log.filter { $0 == .commit }.count == 1, note)
        #expect((doc.selectedRangeReads, doc.textReads) == reads, note)
    }

    // An empty event can still replace the entire mark when delegated.
    // Start each key from an intact mark so one loss cannot hide another.
    @Test(arguments: [false, true], [Field.office, .secure])
    func emptyKeyCannotRemoveTheHeldPart(live: Bool, field: Field) throws {
        for key in Press.allCases where key.literal == "" {
            let rig = try held(field, live: live)
            let doc = rig.document
            let reads = (doc.selectedRangeReads, doc.textReads)
            let answer = try press(key, rig)
            #expect(answer == .consumed, "key: \(key)")
            #expect(doc.text == "前今日はいい天気後", "key: \(key)")
            #expect(doc.markedText == "今日はいい天気", "key: \(key)")
            #expect(rig.writes.isEmpty && rig.core.phase.mark?.held == 3, "key: \(key)")
            #expect((doc.selectedRangeReads, doc.textReads) == reads, "key: \(key)")
        }
    }

    // RepeatedImplicitSplitKeepsBothPrefixesAndStopsIfProtectionChanges.
    @Test(arguments: [false, true])
    func aSecondHeldPartIsCommittedOnceIfProtectionChanges(live: Bool) throws {
        let field = Field.office
        for changes in [false, true] {
            let rig = try held(field, live: live)
            let doc = rig.document
            let reads = (doc.selectedRangeReads, doc.textReads)
            if changes { rig.duringSend = { _ in doc.secure.toggle() } }
            try rig.key(.other, scriptedReply("天気", commit: "いい", live: live), character: "n")
            #expect(doc.text == "前今日はいい天気後")
            if changes {
                #expect(doc.mark == nil && doc.selection == 8..<8 && rig.log.contains(.reset))
                #expect(rig.log.filter { $0 == .commit }.count == 1)
                try rig.key(.character, scriptedReply("い", live: live), character: "i")
                #expect(doc.text == "前今日はいい天気い後" && doc.markedText == "い")
            } else {
                #expect(doc.markedText == "今日はいい天気" && !rig.log.contains(.commit))
                #expect(rig.core.phase.mark?.held == 5)
                try rig.key(.return, scriptedReply(commit: "転機", live: live))
                #expect(doc.text == "前今日はいい転機後" && doc.mark == nil)
                #expect(rig.log.filter { $0 == .commit }.count == 1)
            }
            #expect((doc.selectedRangeReads, doc.textReads) == reads)
        }
    }
}

extension HeldKeyTests {
    @Test(arguments: [false, true])
    func anEmptyPhysicalKeyOnlyStopsForAHeldPrefix(live: Bool) throws {
        let ordinary = try CoreRig(live: live)
        for code in [kVK_Space, kVK_Return, kVK_ANSI_KeypadEnter, kVK_Delete, kVK_ForwardDelete, kVK_Tab] {
            #expect(try fieldKey(code, ordinary) == .passThrough)
        }
        #expect(ordinary.requests.isEmpty && ordinary.writes.isEmpty)
        let rig = try held(.office, live: live)
        #expect(try fieldKey(kVK_ANSI_KeypadEnter, rig) == .consumed)
        #expect(try fieldKey(kVK_Tab, rig) == .consumed)
        #expect(try fieldKey(kVK_Delete, rig, flags: .command) == .passThrough)
        #expect(try fieldKey(kVK_Return, rig, flags: .control) == .passThrough)
        #expect(try fieldKey(kVK_LeftArrow, rig) == .passThrough)
        #expect(rig.document.markedText == "今日はいい天気" && rig.requests.isEmpty)
        let secure = try held(.secure, live: live)
        #expect(try fieldKey(kVK_Tab, secure) == .passThrough)
        #expect(secure.document.markedText == "今日はいい天気" && secure.requests.isEmpty)
    }
}

extension HeldKeyTests {
    private func refusedWord(live: Bool = true) throws -> CoreRig {
        let rig = try converted(.typing, in: .ordinary, live: live)
        rig.nextWriteApplies = false
        try split(rig, .typing)
        try #require(rig.document.markedText == "今日は")
        rig.document.reportedMark = .unavailable
        rig.clearLog()
        return rig
    }

    // The converter calls it .other, but a field types the digit over its mark.
    private func keypadZero(_ rig: CoreRig) throws -> Disposition? {
        let answer = try fieldKey(kVK_ANSI_Keypad0, rig, flags: .numericPad, text: "0")
        if answer == .passThrough { try rig.document.delegated(.character, character: "0") }
        return answer
    }

    @Test(arguments: [false, true], [false, true])
    func ordinaryKeypadZeroFollowsConversion(live: Bool, used: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.converter.replyIfKeySent = scriptedReply(used ? "０" : nil, consumed: used, live: live)
        let answer = try keypadZero(rig)
        #expect(rig.log.filter { $0 == .key }.count == 1)
        #expect(answer == (used ? .consumed : .passThrough))
        #expect(rig.document.text == (used ? "前０後" : "前0後"))
        #expect(rig.document.markedText == (used ? "０" : nil))
    }

    @Test(arguments: [false, true])
    func keypadZeroCannotReplaceANewerWordDuringLookup(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        var inner: Disposition?
        doc.onMarkRead = { [unowned doc, unowned rig] in
            doc.onMarkRead = nil
            do {
                inner = try rig.key(.character, scriptedReply("新", live: live))
            } catch { Issue.record(error) }
        }
        defer { doc.onMarkRead = nil }
        let answer = try keypadZero(rig)
        try #require(inner == .consumed)
        #expect(answer == .consumed)
        #expect(doc.text == "前新後" && doc.markedText == "新")
        #expect(rig.log.filter { $0 == .key }.count == 1)
    }

    @Test(arguments: [false, true])
    func unusedKeypadZeroCannotReplaceAHeldPrefix(live: Bool) throws {
        let rig = try held(.office, live: live)
        rig.converter.replyIfKeySent = scriptedReply(consumed: false, live: live)
        let answer = try keypadZero(rig)
        try #require(rig.log.filter { $0 == .key }.count == 1)
        #expect(answer == .consumed)
        #expect(rig.document.text == "前今日はいい天気後" && rig.document.markedText == "今日はいい天気")
        #expect(rig.writes.isEmpty && rig.core.phase.mark?.held == 3)
        try rig.key(.escape, scriptedReply("", live: live))
        #expect(rig.document.text == "前今日は後" && rig.document.mark == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func keypadZeroDuringRemainderRequiresAnEndedMark(live: Bool, hostEndedMark: Bool) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        var inner: Disposition?
        rig.afterWrite = { driver in
            driver.afterWrite = { nested in
                try #require(doc.text == "前この箸後" && doc.mark == 3..<4)
                if hostEndedMark { doc.mark = nil }
                doc.selection = 4..<5
                inner = try keypadZero(nested)
            }
        }
        try splitDuringNativeInput(rig, live: live)
        #expect(inner == (hostEndedMark ? .passThrough : .consumed))
        #expect(doc.text == (hostEndedMark ? "前この箸0" : "前この箸後"))
        #expect(rig.log.filter { $0 == .key }.count == 1)
    }

    @Test(arguments: [false, true])
    func keypadZeroCannotReplaceARefusedWord(live: Bool) throws {
        let rig = try refusedWord(live: live)
        #expect(try fieldKey(kVK_ANSI_Keypad0, rig, flags: .numericPad, text: "0") == .consumed)
        #expect(rig.writes.isEmpty && rig.document.markedText == "今日は")
        try #require(try fieldKey(kVK_JIS_Eisu, rig, text: "\u{10}") == .consumed)
        try #require(rig.core.mode == .direct)
        #expect(try fieldKey(kVK_ANSI_Keypad0, rig, flags: .numericPad, text: "0") == .consumed)
        #expect(rig.writes.isEmpty && rig.document.markedText == "今日は")
    }

    @Test(arguments: [false, true])
    func directLetterWaitsForTheResetBeforeDelegating(interrupted: Bool) throws {
        let rig = try refusedWord()
        let doc = rig.document
        try #require(try fieldKey(kVK_JIS_Eisu, rig, text: "\u{10}") == .consumed)
        try #require(rig.core.mode == .direct)
        doc.mark = nil
        doc.reportedMark = nil
        if interrupted {
            rig.beforeSend = { driver in
                try driver.key(.directCommand, scriptedReply("新", live: true))
                try #require(driver.document.markedText == "新")
            }
        }
        let answer = try fieldKey(kVK_ANSI_A, rig, text: "a")
        if answer == .passThrough { try doc.delegated(.character, character: "a") }
        #expect(answer == (interrupted ? .consumed : .passThrough))
        #expect(doc.text == (interrupted ? "前今日は新後" : "前今日はa後"))
        #expect(doc.markedText == (interrupted ? "新" : nil))
    }

    @Test func directKeysCannotReplaceARefusedWord() throws {
        let rig = try refusedWord()
        try #require(try fieldKey(kVK_JIS_Eisu, rig, text: "\u{10}") == .consumed)
        try #require(rig.core.mode == .direct)
        #expect(try fieldKey(kVK_ANSI_A, rig, text: "a") == .consumed)
        #expect(try fieldKey(kVK_Return, rig, text: "\r") == .consumed)
        #expect(try fieldKey(kVK_Escape, rig, text: "\u{1b}") == .consumed)
        #expect(!rig.core.hasRemainder && rig.core.phase.mark == nil)
        #expect(rig.writes.isEmpty && rig.document.text == "前今日は後")
        #expect(try fieldKey(kVK_ANSI_A, rig, text: "a") == .passThrough)
    }

    @Test func aLateLetterCannotReplaceAProtectedRefusedWord() throws {
        let rig = try refusedWord()
        let doc = rig.document
        doc.secure = true
        let reads = doc.selectedRangeReads
        let sent = rig.clock
        rig.clock += WaitPolicy.writeLimit(marked: false) + 1
        WaitPolicy.Budget.ended(from: sent, at: rig.clock)
        #expect(try fieldKey(kVK_ANSI_A, rig, text: "a", sent: sent) == .consumed)
        #expect(doc.selectedRangeReads == reads && doc.protectedReads == 0)
        #expect(rig.writes.isEmpty && doc.text == "前今日は後" && doc.mark == 1..<4)
    }
}
