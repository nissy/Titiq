// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

@testable import TitiqInput

// How a field answers around a mark, as the VM traces of 2026-12-23 and 24
// recorded it (#435, #477). The text and the caret of the document are always
// the real ones: only the answers differ. All of them answer the length 0.
// - chromium: the text it answers has no mark in it: nothing past its end,
//   and what stands after the mark at the place of the mark (#478). The mark
//   is reported from a copy of the caret, which starts at 0; the selection is
//   the copy's after the first write of a word, and the real one after that.
//   With no mark the report is hidden, never ended. While it still reports a mark it finished,
//   a word written without a place is reported from that one's start (#504:
//   setMarkedText then changes the length alone).
// - claude: true places, but the text just after a mark was written is still
//   the one before it. A word begun under the report of a finished one is
//   reported as in chromium.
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
    // Where the report of a finished mark began, for a word begun under it.
    private var oldStart: Int?
    // Every record of Chrome and of Claude keeps it. Off: a field that then
    // reports the true place, which no record shows.
    var keepsOldStart = true
    // The selection after the first write of that word was the real one in
    // about half of the records, and in most others still the caret before
    // the write.
    var answersOldCaret = false
    // A Tab that no input method took is typed, as a text view does. Not
    // measured in an application.
    var typesTab = false
    // As Safari was measured with the converter ended (#478): a key no input
    // method took does nothing while a mark is shown. Off: every such key
    // replaces the mark.
    var ignoresKeysOverMark = false
    private var shownSelection: ObservedRange?
    private var markLength = 0
    // The copy catches up with the caret at the key after a commit.
    private var lagging = false

    init(_ kind: Kind, _ text: String = "x", at caret: Int = 1, live: Bool, probe: Bool = false) throws {
        self.kind = kind
        self.live = live
        let doc = FakeDocument(text, selection: caret..<caret)
        rig = try CoreRig(doc, live: live, probe: probe)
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
        let next = ended && doc.mark != nil
        let old = doc.reportedSelection ?? doc.mark.map { .reportedMark(location: $0.lowerBound, length: 0) }
        if ended { writes = 0 }
        ended = false
        guard let mark = doc.mark else {
            let committed = doc.text.utf16.count - before.utf16.count + markLength
            copy = named == nil && writes == 1 ? copy + committed : doc.selection.lowerBound
            writes = 0
            lagging = true
            doc.reportedText = nil
            doc.reportedMark = .unavailable
            doc.reportedSelection = .reportedMark(location: copy, length: 0)
            return
        }
        writes += 1
        lagging = false
        markLength = mark.count
        doc.reportedText = doc.textWithoutMark
        doc.reportedMark = .reportedMark(location: copy, length: mark.count)
        let offset = doc.selection.lowerBound - mark.lowerBound
        if next {
            if !keepsOldStart {
                copy = mark.lowerBound
                doc.reportedMark = nil
            }
            doc.reportedSelection = answersOldCaret ? old : nil
        } else {
            doc.reportedSelection = writes > 1 ? nil
                : .reportedMark(location: copy + offset, length: doc.selection.count)
        }
    }

    private func replacedInClaude(_ before: String) {
        if doc.mark == nil { oldStart = nil }
        doc.reportedSelection = ended && answersOldCaret
            ? doc.mark.map { .reportedMark(location: $0.lowerBound, length: 0) } : nil
        ended = false
        doc.reportedMark = keepsOldStart ? oldStart.flatMap { start in
            doc.mark.map { .reportedMark(location: start, length: $0.count) }
        } : nil
        // An editable page ends in a line break of its own.
        doc.reportedText = doc.mark == nil ? nil : before + "\n"
    }

    // What the field answers once the last key is over.
    func settle() {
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
        if answer == .passThrough { try pass(key, character) }
        return answer
    }

    // What the field does with a key that no input method took.
    func pass(_ key: KeyKind, _ character: String) throws {
        // Measured in Safari and TextEdit, with a mark or without; not in
        // Chrome, where it did nothing (#478).
        if key == .kana, kind == .safari { return try doc.replace("\u{10}") }
        guard !ignoresKeysOverMark || doc.mark == nil else { return }
        switch key {
        case .character, .space, .return, .delete: try doc.delegated(key, character: character)
        case .tab where typesTab: try doc.replace("\t")
        default: break
        }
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
            if kind == .claude, keepsOldStart { oldStart = oldStart ?? mark.lowerBound }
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

    // Another field of the same input is used before this one again.
    func leaveThroughAnotherField(_ other: FakeDocument = FakeDocument("", selection: 0..<0)) throws {
        let doc = doc
        try leave()
        try rig.activate(other)
        try rig.activate(doc)
        try comeBack()
    }

    // A click in the page: as recorded in Chrome, a request to commit comes
    // first, with no selection answered, and the caret moves after it. No
    // click is told to Titiq.
    func pageClick(at caret: Int) throws {
        settle()
        doc.reportedSelection = .absent
        try submit()
        guard doc.mark == nil else { throw CoreRig.Failure.extraKeyAnswer }
        settle()
        doc.selection = caret..<caret
        doc.reportedSelection = nil
        copy = caret
    }

    func submit() throws {
        guard try rig.drive(.submit(rig.owner), reply: nil, then: nil, input: .enter) == nil
        else { throw CoreRig.Failure.extraKeyAnswer }
    }
}
