// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// The Kana key puts U+0010 in the text of an application that gets it: while
// Titiq holds the field, no state hands it on (#478).
@MainActor
struct KanaKeyTests {
    private func kana(_ rig: CoreRig) throws -> Disposition? {
        try rig.drive(.key(rig.owner, .kana), reply: nil, then: nil)
    }

    @Test(arguments: [false, true], [false, true])
    func itStaysWithTheSettingsUnread(marked: Bool, secure: Bool) throws {
        let rig = try CoreRig()
        let doc = rig.document
        if marked { try rig.key(.character, scriptedReply("きょう")) }
        let text = doc.text
        try rig.deactivate()
        rig.preparedSettings = nil
        doc.secure = secure
        try rig.activate(doc)
        rig.clearLog()
        for _ in 0..<2 { #expect(try kana(rig) == .consumed) }
        #expect(doc.text == text && rig.writes.isEmpty && rig.requests.isEmpty && rig.display.modes.isEmpty)
        // It switches there as well.
        #expect(try rig.drive(.key(rig.owner, .eisu), reply: nil, then: nil) == .consumed)
        #expect(rig.core.mode == (marked ? .halfASCII : .direct))
        #expect(try kana(rig) == .consumed)
        #expect(rig.core.mode == .hiragana && rig.display.modes == [marked ? .halfASCII : .direct, .hiragana])
        #expect(doc.text == text && rig.writes.isEmpty && rig.requests.isEmpty)
    }

    @Test(arguments: [false, true])
    func itStaysWhileNothingCanBegin(marked: Bool) throws {
        let rig = try CoreRig()
        if marked { try rig.key(.character, scriptedReply("きょう")) }
        try rig.deactivate()
        rig.owner = Owner(controller: rig.owner.controller, field: rig.owner.field, activation: ActivationID(99))
        guard case .perform(.prepare(let token)) = rig.step(.activate(rig.owner, live: rig.liveFields))
        else { throw CoreRig.Failure.unexpectedCommand }
        #expect(try kana(rig) == .consumed)
        _ = rig.step(.completed(token, .prepared(succeeded: false)))
        #expect(try kana(rig) == .consumed)
        // Eisu is the application's there, as before.
        #expect(try rig.drive(.key(rig.owner, .eisu), reply: nil, then: nil) == .passThrough)
    }

    // Inside an older call, and over a mark that could not end.
    @Test func itStaysInsideACallAndOverAMarkThatStays() throws {
        let rig = try CoreRig()
        let doc = rig.document
        rig.duringWrite = { driver in
            let answer = try driver.drive(.key(driver.owner, .kana), reply: nil, then: nil)
            #expect(answer == .consumed)
        }
        try rig.key(.character, scriptedReply("きょう"))
        #expect(doc.text == "前きょう後")
        try rig.activate(FakeDocument("左右", selection: 1..<1))
        doc.reportedMark = .reportedMark(location: 0, length: 3)
        try rig.activate(doc)
        rig.converter.replyIfKeySent = scriptedReply(consumed: false)
        #expect(try kana(rig) == .consumed)
        #expect(doc.text == "前きょう後")
    }

    // The field went away while the key was handled.
    @Test func itStaysWhenTheFieldGoesAway() throws {
        let rig = try CoreRig()
        rig.duringObservation = { $0.executor.release(retaken: { false }) }
        #expect(try kana(rig) == .consumed)
    }

    // A field Titiq left, and a shortcut, are the application's.
    @Test func itIsTheApplicationsElsewhere() throws {
        let rig = try CoreRig()
        #expect(try rig.drive(.key(rig.owner, .unmapped), reply: nil, then: nil) == .passThrough)
        try rig.deactivate()
        #expect(try kana(rig) == .passThrough)
    }

    // The word ends at the letter, and the Kana key after it types nothing,
    // as measured in Safari with no mark: "今日はa" and U+0010.
    @Test(arguments: [false, true])
    func itTypesNothingAfterTheWord(live: Bool) throws {
        let field = try FieldModel(.safari, live: live)
        try field.show("き", "きょう")
        try field.press(.return)
        try field.leave()
        field.rig.preparedSettings = nil
        try field.comeBack()
        for key in [KeyKind.character, .kana, .character] { try field.press(key) }
        #expect(field.doc.text == "xきょうaa")
    }

    // With the converter running it does what it did: the first press asks
    // for hiragana, and the second for the word again.
    @Test(arguments: [false, true])
    func itStillSwitchesAndReconverts(live: Bool) throws {
        let rig = try CoreRig(mode: .halfASCII, live: live)
        #expect(try rig.key(.kana) == .consumed)
        #expect(rig.core.mode == .hiragana)
        try rig.key(.character, scriptedReply("よみ", live: live))
        rig.clearLog()
        #expect(try rig.key(.kana) == .consumed)
        #expect(try rig.key(.kana, scriptedReply("ヨミ", live: live)) == .consumed)
        #expect(rig.document.text == "前ヨミ後" && !rig.log.contains(.delegate))
    }
}
