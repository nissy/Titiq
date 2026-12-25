// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// The session's reading is dropped first of all once the settings are read:
// until then the converter is told nothing, and it still holds the word.
extension UnreadSettingsTests {
    private func ended(live: Bool) throws -> (FieldModel, InputSettings?) {
        let field = try model(.safari, live: live)
        try field.show("き", "きょう")
        let settings = field.rig.preparedSettings
        try comeBack(field)
        #expect(try field.press(.return) == .consumed)
        try #require(!field.rig.session.reading.isEmpty && field.rig.requests.isEmpty)
        field.rig.preparedSettings = settings
        return (field, settings)
    }

    private func expectFresh(_ field: FieldModel, _ text: String) throws {
        try field.press(.character, character: "い")
        #expect(field.doc.text == text && field.doc.markedText == "い", "\(field.doc.text)")
    }

    @Test(arguments: [false, true], [false, true])
    func theOldReadingIsDroppedBeforeTheNextKey(live: Bool, away: Bool) throws {
        let (field, _) = try ended(live: live)
        if away { try field.rig.deactivate() }
        try field.rig.activate(field.doc)
        #expect(field.rig.log.filter { $0 == .prepare || $0 == .reset }.suffix(2) == [.prepare, .reset])
        try expectFresh(field, "xきょうい")
    }

    @Test(arguments: [false, true])
    func theOldReadingIsDroppedInAnotherField(live: Bool) throws {
        let (field, _) = try ended(live: live)
        let other = FakeDocument("", selection: 0..<0)
        try field.rig.activate(other)
        try field.rig.key(.character, scriptedReply("い", live: live))
        #expect(field.rig.session.resets + field.rig.session.failedResets > 0)
        #expect(other.text == "い" && field.doc === other)
    }

    // The field is left as the reset is about to be sent: it was not, and is
    // still owed.
    @Test(arguments: [false, true])
    func aCancelledResetIsStillOwed(live: Bool) throws {
        let (field, _) = try ended(live: live)
        let rig = field.rig, doc = field.doc
        try rig.deactivate()
        rig.beforeSend = { try $0.deactivate() }
        try rig.activate(doc)
        try #require(!rig.session.reading.isEmpty)
        try rig.activate(doc)
        #expect(rig.session.reading.isEmpty)
        try expectFresh(field, "xきょうい")
    }

    // A key inside that reset is the application's, as any while the field is
    // being prepared; the reading is dropped all the same.
    @Test(arguments: [false, true])
    func aKeyInsideTheResetIsTheApplications(live: Bool) throws {
        let (field, _) = try ended(live: live)
        let rig = field.rig, doc = field.doc
        try rig.deactivate()
        rig.beforeSend = { driver in
            let answer = try driver.press(.text("い"))
            #expect(answer == .passThrough)
        }
        try rig.activate(doc)
        #expect(doc.text == "xきょうa" && rig.session.reading.isEmpty, "\(doc.text)")
        try expectFresh(field, "xきょうaい")
    }
}

// Each rule beside the case it does not hold for.
extension UnreadSettingsTests {
    // Only an answer pays the reset. One cancelled before its call is still
    // owed, and the next key sends it before anything of its own.
    @Test(arguments: [false, true])
    func onlyAnAnswerPaysTheReset(cancelled: Bool) throws {
        let (field, settings) = try ended(live: false)
        let rig = field.rig, doc = field.doc
        try rig.deactivate()
        rig.owner = Owner(controller: rig.owner.controller, field: rig.owner.field, activation: ActivationID(99))
        guard case .perform(.prepare(let token)) = rig.step(.activate(rig.owner, live: rig.liveFields)),
              case .perform(.send(let reset)) = rig.step(.completed(token, .prepared(
                succeeded: true, capabilities: doc.capabilities, settings: settings.map(SettingsReading.read)))),
              case .resetContext = reset.kind else { throw CoreRig.Failure.unexpectedCommand }
        #expect(rig.core.owesReset)
        if !cancelled { #expect(rig.core.beginRequest(reset)) }
        _ = rig.step(.completed(token, .server(reset.id, cancelled ? .cancelledBeforeCall
                                               : .replied(scriptedReply(), protection: .normal))))
        #expect(rig.core.owesReset == cancelled)
        guard case .perform(.observe(let key)) = rig.step(.key(rig.owner, .character)),
              case .perform(.send(let first)) = rig.step(.host(key, .observed(doc.observation)))
        else { throw CoreRig.Failure.unexpectedCommand }
        if case .resetContext = first.kind { #expect(cancelled) } else { #expect(!cancelled) }
    }

    // A mark of no known place, and a caret that does not tell it: with the
    // converter the word is written over the mark, unnamed. Without its
    // settings that write could stand at the caret, so none is made.
    @Test(arguments: [false, true], [KeyKind.return, .tab])
    func aWordOfNoKnownPlaceIsWrittenOnlyWithSettings(unread: Bool, key: KeyKind) throws {
        let rig = try CoreRig()
        let doc = rig.document
        try rig.key(.character, scriptedReply("きょう"))
        rig.core.changeMark { $0.place = .unknown(.once) }
        try rig.deactivate()
        doc.selection = 2..<3
        if unread { rig.preparedSettings = nil }
        try rig.activate(doc)
        rig.clearLog()
        let answer = try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
        #expect(answer == (unread ? .passThrough : .consumed))
        #expect(rig.writes.count == (unread ? 0 : 1) && doc.text == "前きょう後")
    }
}

// With the converter running.
extension UnreadSettingsTests {
    // Back through another field: the word Claude had finished is not written
    // again at the caret, whichever way it is recorded.
    @Test(arguments: FieldModel.Kind.allCases, [KeyKind.return, .character])
    func throughAnotherFieldTheWordStaysOnce(kind: FieldModel.Kind, key: KeyKind) throws {
        for (live, word) in [false, true].flatMap({ live in Word.allCases.map { (live, $0) } }) {
            guard word != .clause && word != .clauses || key == .return else { continue }
            let field = try model(kind, live: live)
            let text = try write(word, in: field)
            try field.leaveThroughAnotherField()
            #expect(try field.press(key, character: "い") == .consumed)
            #expect(field.doc.text == text + (key == .character ? "い" : ""), "\(live) \(word) \(field.doc.text)")
        }
    }

    // Protected as the user comes back: any key that ends a word ends this
    // one, and none is stopped (#401).
    @Test(arguments: [false, true], committing + [.delete])
    func protectionStopsNoKey(live: Bool, key: KeyKind) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("きょう", live: live))
        try rig.deactivate()
        doc.secure = true
        let reads = doc.selectedRangeReads
        try rig.activate(doc)
        rig.converter.replyIfKeySent = scriptedReply(consumed: false)
        #expect(try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
                == (key == .delete ? .passThrough : .consumed))
        #expect(doc.text == "前きょう後" && doc.mark == nil && rig.core.phase.mark == nil)
        #expect(doc.protectedReads == 0 && doc.selectedRangeReads == reads)
    }

    // The converter did not use a key that would replace the mark.
    @Test(arguments: [false, true], replacing)
    func anUnusedKeyDoesNotReplaceTheWord(live: Bool, key: KeyKind) throws {
        let field = try model(.safari, live: live)
        try field.show("き", "きょう")
        field.rig.converter.replyIfKeySent = nil
        _ = try field.press(key, scriptedReply(consumed: false))
        let text = switch key {
        case .character: "xきょうa"
        case .delete: "xきょ"
        default: "xきょう"
        }
        // The letter is asked again, and begins a word of its own.
        #expect(field.doc.text == text && field.doc.markedText == (key == .character ? "a" : nil), "\(field.doc.text)")
    }

    // Nor one on the way back, or after a click: that word ends by its place.
    @Test(arguments: [false, true], replacing)
    func anUnusedKeyDoesNotReplaceTheWordLeft(clicked: Bool, key: KeyKind) throws {
        for (kind, live) in FieldModel.Kind.allCases.flatMap({ [($0, false), ($0, true)] }) {
            // A click ends the word in the other two (pageClick).
            guard !clicked || kind == .safari else { continue }
            let field = try model(kind, live: live)
            try field.show("き", "きょう")
            if clicked { try field.rig.notify(.click(field.rig.owner)) } else { try field.leaveAndComeBack() }
            _ = try field.press(key, scriptedReply(consumed: false))
            let kept = key == .delete ? "xきょ" : key == .character ? "xきょうa" : "xきょう"
            #expect(field.doc.text == kept, "\(kind) \(live) \(field.doc.text)")
            #expect(field.doc.markedText == nil || key == .character, "\(kind) \(live)")
            // Chrome had finished the word: nothing is written there.
            let ends = field.rig.writes.filter(\.isCommit).map(\.target)
            let place = try #require(DocumentRange(location: 1, length: 3))
            #expect(ends == (kind == .chromium ? [] : [.selection(place)]))
        }
    }

    // The field shows the mark elsewhere on the way back: the first key that
    // would replace it is stopped, and at most that one.
    @Test(arguments: [false, true], replacing)
    func aMarkShownElsewhereStopsOneKey(live: Bool, key: KeyKind) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("きょう", live: live))
        try rig.activate(FakeDocument("左右", selection: 1..<1))
        doc.reportedMark = .reportedMark(location: 0, length: 3)
        try rig.activate(doc)
        rig.converter.replyIfKeySent = scriptedReply(consumed: false)
        #expect(try rig.drive(.key(rig.owner, key), reply: nil, then: nil) == .consumed)
        #expect(doc.text == "前きょう後" && rig.writes.allSatisfy { !$0.isCommit })
        #expect(try rig.drive(.key(rig.owner, key), reply: nil, then: nil) == .passThrough)
        #expect(rig.core.phase.mark == nil)
    }

    // The application still reports the mark while it takes the commit: the
    // letter it hands on inside that call goes in once, as before.
    @Test(arguments: [false, true])
    func aLetterInsideTheCommitGoesIn(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("きょう", live: live))
        rig.afterWrite = { driver in
            doc.reportedMark = .reportedMark(location: 1, length: 3)
            let answer = try driver.key(.character)
            #expect(answer == .passThrough)
            doc.reportedMark = nil
        }
        try rig.key(.return, scriptedReply(commit: "きょう", live: live))
        #expect(doc.text == "前きょうa後")
    }
}

private extension WritePlan {
    var isCommit: Bool { if case .commit = action { true } else { false } }
}
