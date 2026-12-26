// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// With the settings unread, a key the application handles while the word left
// is being ended (#478). The converter had neither key.
@MainActor
struct OvertakenUnreadTests {
    enum Moment: CaseIterable, Sendable { case before, during, after }

    private func returned(live: Bool) throws -> FieldModel {
        let field = try FieldModel(.safari, live: live)
        field.ignoresKeysOverMark = true
        try field.show("き", "きょう")
        try field.leave()
        field.rig.preparedSettings = nil
        try field.comeBack()
        field.rig.clearLog()
        return field
    }

    private func hook(_ moment: Moment, _ rig: CoreRig, _ body: @escaping CoreRig.Hook) {
        switch moment {
        case .before: rig.beforeWrite = body
        case .during: rig.duringWrite = body
        case .after: rig.afterWrite = body
        }
    }

    // Once the write began, the mark is not known to be gone when the key
    // outside is answered: that key is dropped, never typed over the word.
    // Inside insertText this field takes no key over its mark.
    @Test(arguments: [KeyKind.character, .return, .delete], Moment.allCases)
    func theWordStays(inner: KeyKind, moment: Moment) throws {
        for (live, outer) in [(false, KeyKind.character), (true, .character), (false, .delete), (true, .delete)] {
            let field = try returned(live: live)
            var answer: Disposition?
            hook(moment, field.rig) { _ in answer = try field.press(inner, character: "b") }
            #expect(try field.press(outer) == (moment == .before ? .passThrough : .consumed))
            // Return that ends the word is spent on it, as when alone.
            #expect(answer == (inner == .return && moment == .before ? .consumed : .passThrough))
            var text = "xきょう"
            if moment != .during {
                switch inner {
                case .character: text += "b"
                case .return where moment == .after: text += "\n"
                case .delete: text.removeLast()
                default: break
                }
            }
            if moment == .before {
                if outer == .character { text += "a" } else { text.removeLast() }
            }
            #expect(field.doc.text == text, "\(live) \(outer): \(field.doc.text)")
            #expect(try field.press(.character, character: "c") == .passThrough)
            #expect(field.doc.text == text + "c" && field.doc.mark == nil && field.rig.core.phase.mark == nil,
                    "\(live) \(outer): \(field.doc.text)")
        }
    }

    // Eisu only switches: it neither overtakes the key outside nor is dropped.
    @Test(arguments: Moment.allCases, [false, true])
    func eisuInsideOnlySwitches(moment: Moment, live: Bool) throws {
        for outer in [KeyKind.character, .delete] {
            let field = try returned(live: live)
            var answer: Disposition?
            hook(moment, field.rig) { _ in answer = try field.press(.eisu) }
            #expect(try field.press(outer) == .passThrough)
            #expect(answer == .consumed && [.direct, .halfASCII].contains(field.rig.core.mode))
            #expect(field.doc.text == (outer == .character ? "xきょうa" : "xきょ"), "\(field.doc.text)")
            #expect(field.doc.mark == nil && field.rig.core.phase.mark == nil)
            #expect(field.rig.display.modes == [field.rig.core.mode])
        }
    }

    // The key inside could not end the word: the one outside does not go
    // over the mark that stays.
    @Test(arguments: [false, true], [KeyKind.character, .delete])
    func aMarkThatStaysKeepsTheKeyOutside(live: Bool, outer: KeyKind) throws {
        let field = try returned(live: live)
        field.ignoresKeysOverMark = false
        field.rig.beforeWrite = { _ in
            field.doc.reportedMark = .reportedMark(location: 0, length: 3)
            let answer = try field.press(.character, character: "b")
            #expect(answer == .consumed)
        }
        #expect(try field.press(outer) == .consumed)
        #expect(field.doc.text == "xきょう" && field.rig.core.phase.mark != nil, "\(field.doc.text)")
    }
}
