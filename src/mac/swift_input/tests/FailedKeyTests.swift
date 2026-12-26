// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// A key over a word failed on its way to the converter (#478): the word ends
// once as shown, and a letter is sent again only to a session without it.
@MainActor
struct FailedKeyTests {
    nonisolated static let errors: [Reply.Error?] = [.restoreFailed, .failure, .other, nil]

    private func failed(_ error: Reply.Error?) -> Reply {
        scriptedReply(mode: nil, consumed: nil, sent: false, error: error)
    }

    @Test(arguments: errors, [false, true])
    func theWordEndsOnceAndTheLetterFollows(error: Reply.Error?, live: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.press(.text("きょう"))
        rig.clearLog()
        rig.converter.replyIfKeySent = failed(error)
        #expect(try rig.press(.text("a")) == .consumed)
        // The session no longer has the word, whoever dropped it.
        #expect(doc.text == "前きょうa後" && doc.markedText == "a", "\(doc.text)")
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(rig.log.filter { [.key, .reset].contains($0) }
                == (error == .restoreFailed ? [.key, .key] : [.key, .reset, .key]))
        #expect(!rig.core.owesReset)
    }

    // The session could not be told to drop the word: the letter is not sent
    // to it now, and the next key drops it first.
    @Test(arguments: [false, true])
    func withoutTheResetTheLetterIsNotSentAgain(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.press(.text("きょう"))
        rig.clearLog()
        rig.converter.replyIfKeySent = failed(.failure)
        rig.converter.resetSucceeds = false
        _ = try rig.press(.text("a"))
        #expect(doc.text.hasPrefix("前きょう") && doc.mark == nil && rig.core.owesReset, "\(doc.text)")
        #expect(rig.log.filter { $0 == .key }.count == 1)
        rig.converter.resetSucceeds = true
        #expect(try rig.press(.text("b"), character: "b") == .consumed)
        #expect(doc.markedText == "b" && !rig.core.owesReset, "\(doc.text)")
        #expect(!doc.text.contains("きょうきょう"))
    }

    @Test(arguments: [KeyKind.return, .space, .escape, .tab, .arrow], [false, true])
    func anotherKeyOnlyEndsTheWord(key: KeyKind, live: Bool) throws {
        for error in Self.errors {
            let rig = try CoreRig(live: live)
            try rig.press(.text("きょう"))
            rig.converter.replyIfKeySent = failed(error)
            #expect(try rig.drive(.key(rig.owner, key), reply: nil, then: nil) == .consumed)
            #expect(rig.document.text == "前きょう後" && rig.document.mark == nil)
            #expect(try rig.press(.text("b")) == .consumed)
            #expect(rig.document.markedText == "b" && rig.document.text == "前きょうb後")
        }
    }

    // The word cannot be ended: one key is stopped (G), and the next one is
    // the last (H). The text is still there, once.
    @Test(arguments: errors, [false, true])
    func aWordThatCannotEndStopsOneKey(error: Reply.Error?, live: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.press(.text("きょう"))
        doc.reportedMark = .reportedMark(location: 0, length: 3)
        doc.reportedText = "別の文章です"
        rig.converter.replyIfKeySent = failed(error)
        #expect(try rig.drive(.key(rig.owner, .return), reply: nil, then: nil) == .consumed)
        #expect(doc.text == "前きょう後" && rig.core.phase.mark?.stopped == true)
        rig.converter.replyIfKeySent = failed(error)
        _ = try rig.drive(.key(rig.owner, .return), reply: nil, then: nil)
        #expect(doc.text.contains("きょう") && !doc.text.contains("きょうきょう"), "\(doc.text)")
        #expect(rig.core.phase.mark == nil)
    }

    // Word answers no selection: it is ended from the failing key on.
    @Test(arguments: [false, true])
    func inWordTheTextStays(live: Bool) throws {
        let doc = FakeDocument()
        doc.capabilities = EditProof.capabilities(bundle: "com.microsoft.Word", prefix: "test")
        let rig = try CoreRig(doc, live: live)
        try rig.press(.text("きょう"))
        for _ in 0..<2 {
            rig.converter.replyIfKeySent = failed(.restoreFailed)
            _ = try rig.press(.text("a"))
        }
        #expect(doc.text.hasPrefix("前きょう") && !doc.text.contains("きょうきょう"), "\(doc.text)")
    }

    // Under protection no key is stopped (F).
    @Test(arguments: [KeyKind.return, .character], [false, true])
    func underProtectionTheKeyIsNotStopped(key: KeyKind, live: Bool) throws {
        let doc = FakeDocument()
        doc.secure = true
        let rig = try CoreRig(doc, live: live)
        try rig.press(.text("きょう"))
        doc.reportedMark = .unavailable
        rig.converter.replyIfKeySent = failed(.restoreFailed)
        _ = try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
        #expect(rig.core.phase.mark?.stopped != true && doc.protectedReads == 0)
    }

    // What waits for nothing leaves the word and the session as they are.
    @Test(arguments: [false, true])
    func aModifierAloneChangesNothing(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("きょう"))
        rig.clearLog()
        rig.converter.replyIfKeySent = failed(.failure)
        #expect(try rig.drive(.modifier(rig.owner, .other), reply: nil, then: nil) == .passThrough)
        #expect(rig.document.markedText == "きょう" && rig.writes.isEmpty && !rig.core.owesReset)
    }

    // A letter that no word waits for is the application's.
    @Test(arguments: errors)
    func withNoWordTheLetterIsTheApplications(error: Reply.Error?) throws {
        guard error != .restoreFailed else { return }
        let rig = try CoreRig()
        rig.converter.replyIfKeySent = failed(error)
        #expect(try rig.press(.text("a")) == .passThrough)
        #expect(rig.document.text == "前a後")
    }
}
