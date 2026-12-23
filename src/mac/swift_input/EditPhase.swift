// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqSplitMark

// What an edit holds, as the read-only document view: its mark, the commit
// Undo may take back, and a split's remainder (EditPhase). Core changes it
// only through EditStage (InputState.swift).
struct Mark {
    let version: EditVersion
    let text: String
    var range: DocumentRange?
    enum Continuity { case unknown, tracked(tail: Int?, previous: Set<Int>), interrupted }
    var continuity = Continuity.unknown
    let protection: Protection
    let selection: MarkedRange
    let styling: MarkStyle
    var anchored: Bool
    var undo: UndoEvidence?
    // held: UTF-16 units at the start of the text that the session already
    // committed in this same edit, still marked because the field cannot
    // locate the rest (#211, #214, #348). A new edit or another destination
    // never carries them.
    var held = 0
    var unplaced = Unplaced.never
    // A key was stopped while this mark could not be settled
    // (Core.leaveUnsettled). It ends with the mark: a new one is made without it.
    var stopped = false
    var heldText: String { String(decoding: text.utf16.prefix(held), as: UTF16.self) }

    // A mark that met protection without a proven place: what the
    // application reports may be its caret, so only the length can be
    // compared and no place is named. A write then touches what the user's
    // own key would replace, the mark or else the selection. It is tried
    // once: an application that keeps reporting the mark would repeat the
    // text at each key, and no key may be held for it (#239, #401).
    enum Unplaced { case never, once, spent }

    // It met protection, or its reading was taken from the session (#258).
    mutating func allowUnplaced() {
        if range == nil, unplaced == .never { unplaced = .once }
    }

    enum UndoEvidence {
        case preview(Committed, inferred: DocumentRange?)
        case restored(length: Int, inferred: DocumentRange?)
    }

    var original: Committed? {
        guard case .preview(let value, _) = undo else { return nil }
        return value
    }
    var knownLength: Int? {
        if case .restored(let length, _) = undo { return length }
        return original?.span.length
    }
    var previousCaret: DocumentRange? {
        switch undo {
        case .preview(_, let caret), .restored(_, let caret): return caret
        case nil: return nil
        }
    }

    mutating func releaseOriginal() {
        if case .preview(let value, let caret) = undo {
            undo = .restored(length: value.span.length, inferred: caret)
        }
    }

    func span(at range: DocumentRange) -> AnchoredSpan {
        AnchoredSpan(range: range, text: text, knownLength: knownLength, previousCaret: previousCaret)
    }

    func proof(_ range: DocumentRange, _ protection: Protection) -> Proof {
        .mark(span(at: range), protection: protection)
    }
}

struct Committed: Sendable {
    let id: UInt64
    let text: String
    let span: DocumentRange
    let caret: DocumentRange
    let cursorOffset: Int32

    func matches(_ reply: Reply) -> Bool {
        guard reply.sent, reply.consumed == true, reply.result == nil,
              let preedit = reply.preedit, !preedit.text.isEmpty,
              let deletion = reply.deletion else { return false }
        let count = text.unicodeScalars.count
        return deletion.length == Int32(exactly: count)
            && deletion.offset == Int32(exactly: -count - Int(cursorOffset))
    }
}

// Where Titiq's last write left the caret. Once the application reports it
// elsewhere, the text may have changed without a key or a click that Titiq
// saw, as by Cmd+V (#415). Undo can end before the place does: a commit may
// have none, and the learning of a commit outlives it (#327, #329).
enum Resting {
    case unknown
    case caret(DocumentRange, start: Int = 0)
    // The host decides how much Backspace deletes. Keep only possible
    // positions in the commit, never its text or an Undo target (#442).
    case deleting(ClosedRange<Int>)
    case committed(Committed)
    // An interrupted mark was ended at this range by name. The application
    // may keep a part of the word selected (#435).
    case finished(DocumentRange)

    var caret: DocumentRange? {
        switch self {
        case .unknown, .deleting, .finished: return nil
        case .caret(let caret, _): return caret
        case .committed(let commit): return commit.caret
        }
    }

    func afterDelete(at selection: DocumentRange?) -> Resting {
        switch self {
        case .unknown, .finished: return .unknown
        case .committed: return withoutUndo.afterDelete(at: selection)
        case .caret(let caret, let start):
            guard start <= caret.location else { return .unknown }
            return .deleting(start...caret.location)
        case .deleting(let positions):
            guard let selection else { return self }
            guard !moved(to: selection) else { return .unknown }
            return .deleting(positions.lowerBound...selection.location)
        }
    }

    func moved(to selection: DocumentRange) -> Bool {
        if case .deleting(let positions) = self {
            return selection.length != 0 || !positions.contains(selection.location)
        }
        if case .finished(let word) = self {
            return selection.location < word.location || selection.end > word.end
        }
        guard let caret else { return false }
        return caret != selection
    }

    var withoutUndo: Resting {
        if case .committed(let commit) = self { return .caret(commit.caret, start: commit.span.location) }
        return self
    }
}

struct Remainder {
    let edit: EditID
    let prefix: SelectedText
    let caret: DocumentRange
    let text: String
    let selection: MarkedRange
    let styling: MarkStyle
    var documentLength: Int?
}

// This is the read-only document view. A suspended field is still an
// editing field; it requires an anchor when the client becomes active.
enum EditPhase {
    case idle(Resting)
    case editing(Mark)
    case away(Mark)
    case recovering(Mark)
    case remainder(Remainder?, RestWait)

    var undoTarget: Committed? {
        if case .idle(.committed(let target)) = self { return target }
        return nil
    }

    var restingCaret: DocumentRange? {
        if case .idle(let resting) = self { return resting.caret }
        return nil
    }

    var mark: Mark? {
        switch self {
        case .editing(let value), .recovering(let value): return value
        case .away(var value):
            value.anchored = true
            return value
        case .idle, .remainder: return nil
        }
    }

    var stopped: Bool {
        if case .remainder(_, let wait) = self { return wait.stopped }
        return mark?.stopped == true
    }

    var stoppingKey: EditPhase {
        switch self {
        case .editing(var mark):
            mark.stopped = true
            return .editing(mark)
        case .away(var mark):
            mark.stopped = true
            return .away(mark)
        case .recovering(var mark):
            mark.stopped = true
            return .recovering(mark)
        case .remainder(let rest, let wait): return .remainder(rest, RestWait(stopped: true, mark: wait.mark))
        case .idle: return self
        }
    }

    var requiringProof: EditPhase {
        switch self {
        case .editing(var mark):
            mark.anchored = true
            return .editing(mark)
        case .recovering(var mark):
            mark.anchored = true
            return .recovering(mark)
        case .away, .idle, .remainder: return self
        }
    }

    var meetingProtection: EditPhase {
        guard var mark else { return self }
        mark.allowUnplaced()
        switch self {
        case .editing: return .editing(mark)
        case .recovering: return .recovering(mark)
        case .away(let left):
            mark.anchored = left.anchored
            return .away(mark)
        case .idle, .remainder: return self
        }
    }

    var afterLeaving: EditPhase {
        switch self {
        case .editing(let mark), .away(let mark):
            return .away(mark)
        case .recovering(var mark):
            mark.anchored = true
            return .recovering(mark)
        case .idle: return .idle(.unknown)
        case .remainder: return self
        }
    }
}

extension EditPhase {
    var isEditing: Bool { if case .editing = self { true } else { false } }
    var isIdle: Bool { if case .idle = self { true } else { false } }
    var isRecovering: Bool { if case .recovering = self { true } else { false } }
}
