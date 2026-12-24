// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

@testable import TitiqInput

// How a field answers around a mark, as the VM traces of 2026-12-23 and 24
// recorded it (#435, #477). The text and the caret of the document are always
// the real ones: only the answers differ. All of them answer the length 0.
// - chromium: no text while a mark is reported. The mark is reported from a
//   copy of the caret, which starts at 0; the selection is the copy's after
//   the first write of a word, and the real one after that. With no mark the
//   report is hidden, never ended.
// - claude: true places, but the text just after a mark was written is still
//   the one before it.
// - safari: true places and text.
// Leaving the application ends the mark in the first two, which go on
// reporting it; in Safari it stays.
@MainActor
final class FieldModel {
    enum Kind: CaseIterable, Sendable { case chromium, claude, safari }

    let kind: Kind
    let live: Bool
    let rig: CoreRig
    var doc: FakeDocument { rig.document }
    private var copy = 0
    private var writes = 0
    private var ended = false
    private var shownSelection: ObservedRange?
    private var markLength = 0
    // The copy catches up with the caret at the key after a commit.
    private var lagging = false

    init(_ kind: Kind, _ text: String = "x", at caret: Int = 1, live: Bool) throws {
        self.kind = kind
        self.live = live
        let doc = FakeDocument(text, selection: caret..<caret)
        rig = try CoreRig(doc, live: live)
        doc.reportedLength = 0
        if kind == .chromium {
            doc.reportedMark = .unavailable
            doc.reportedSelection = .reportedMark(location: 0, length: 0)
        }
        doc.clipsReads = kind == .safari
        doc.onReplaced = { [unowned self] before, named in
            switch self.kind {
            case .chromium: self.replacedInChromium(before, named)
            case .claude: self.replacedInClaude(before)
            case .safari: break
            }
        }
    }

    private func replacedInChromium(_ before: String, _ named: Range<Int>?) {
        if ended {
            // The next word begins where the field shows its caret.
            if writes < 2, case .value(let shown)? = shownSelection {
                copy = shown.location
            } else {
                copy = doc.mark?.lowerBound ?? doc.selection.lowerBound
            }
            writes = 0
        }
        ended = false
        guard let mark = doc.mark else {
            let committed = doc.text.utf16.count - before.utf16.count + markLength
            copy = named == nil && writes == 1 ? copy + committed : doc.selection.lowerBound
            writes = 0
            lagging = true
            doc.readable = true
            doc.reportedMark = .unavailable
            doc.reportedSelection = .reportedMark(location: copy, length: 0)
            return
        }
        writes += 1
        lagging = false
        markLength = mark.count
        doc.readable = false
        doc.reportedMark = .reportedMark(location: copy, length: mark.count)
        let offset = doc.selection.lowerBound - mark.lowerBound
        doc.reportedSelection = writes > 1 ? nil
            : .reportedMark(location: copy + offset, length: doc.selection.count)
    }

    private func replacedInClaude(_ before: String) {
        ended = false
        doc.reportedMark = nil
        // An editable page ends in a line break of its own.
        doc.reportedText = doc.mark == nil ? nil : before + "\n"
    }

    // What the field answers once the last key is over.
    private func settle() {
        switch kind {
        case .chromium where lagging:
            lagging = false
            copy = doc.selection.lowerBound
            doc.reportedSelection = nil
        case .claude: doc.reportedText = nil
        case .chromium, .safari: break
        }
    }

    // A key, with the converter's answer if it is asked, or else what the
    // session makes of it. A key not used up reaches the field.
    @discardableResult
    func press(_ key: KeyKind, _ reply: Reply? = nil, character: String = "a") throws -> Disposition? {
        settle()
        rig.converter.replyIfKeySent = reply
        defer { rig.converter.replyIfKeySent = nil }
        let input: FakeSession.Input = switch key {
        case .return: .enter
        case .escape: .escape
        case .delete: .delete
        case .character: .text(character)
        default: .modifier
        }
        let answer = try rig.drive(.key(rig.owner, key), reply: nil, then: nil, input: input, literal: character)
        if answer == .passThrough, [.character, .space, .return, .delete].contains(key) {
            try doc.delegated(key, character: character)
        }
        return answer
    }

    func show(_ readings: String...) throws {
        for reading in readings { try press(.character, scriptedReply(reading, live: live)) }
    }

    func convert(_ word: String, selecting clause: Range<Int>? = nil) throws {
        try press(.space, scriptedReply(word, live: live))
        if let clause { doc.selection = clause }
    }

    // A key that commits a word and begins the next one.
    func goOn(_ word: String, then next: String) throws {
        try press(.character, scriptedReply(next, commit: word, live: live, replayKeyAfterCommit: true))
    }

    // Another application comes to the front, and this one again. The order
    // is the recorded one: a request to commit falls between the two, except
    // in Safari.
    func leave() throws {
        settle()
        try rig.deactivate()
        guard kind != .safari else { return }
        if let mark = doc.mark {
            shownSelection = doc.reportedSelection
            if doc.reportedMark == nil {
                doc.reportedMark = .reportedMark(location: mark.lowerBound, length: mark.count)
            }
            doc.mark = nil
            doc.reportedSelection = .absent
            ended = true
        }
        try rig.activate(doc)
        try submit()
        try rig.deactivate()
    }

    func comeBack(mode: InputMode = .hiragana) throws {
        try rig.activate(doc)
        try rig.notify(.mode(rig.owner, mode))
        if ended { doc.reportedSelection = kind == .chromium && writes < 2 ? shownSelection : nil }
    }

    func leaveAndComeBack(mode: InputMode = .hiragana) throws {
        try leave()
        try comeBack(mode: mode)
    }

    func submit() throws {
        guard try rig.drive(.submit(rig.owner), reply: nil, then: nil, input: .enter) == nil
        else { throw CoreRig.Failure.extraKeyAnswer }
    }
}
