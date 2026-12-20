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
    // Where the application last reported this mark while the field was
    // protected. Ordinary writes do not use it: recovery alone does, for a
    // mark of no known range, and only if the report is still the same. It
    // belongs to the mark, not to the operation that read it: that operation
    // can be interrupted, and the next write makes a new mark (#401).
    var reported: DocumentRange?
    let protection: Protection
    let selection: MarkedRange
    let styling: MarkStyle
    var anchored: Bool
    var undo: UndoEvidence?
    // held: UTF-16 units at the start of the text that the session already
    // committed in this same edit, still shown marked because the field has
    // no usable length to place a prefix (#211). Only Core.held(_:) adds
    // them to a reply; a new edit or another destination never carries them.
    var held = 0
    var heldText: String { String(decoding: text.utf16.prefix(held), as: UTF16.self) }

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

    // As recovery looks for it.
    var placed: Mark {
        var mark = self
        if range == nil { mark.range = reported }
        return mark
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
    case idle(Committed?)
    case editing(Mark)
    case away(Mark)
    case recovering(Mark)
    case remainder(Remainder?)

    var undoTarget: Committed? {
        if case .idle(let target) = self { return target }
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

    var afterLeaving: EditPhase {
        switch self {
        case .editing(let mark), .away(let mark):
            return .away(mark)
        case .recovering(var mark):
            mark.anchored = true
            return .recovering(mark)
        case .idle: return .idle(nil)
        case .remainder: return self
        }
    }
}

extension EditPhase {
    var isEditing: Bool { if case .editing = self { true } else { false } }
    var isIdle: Bool { if case .idle = self { true } else { false } }
    var isRecovering: Bool { if case .recovering = self { true } else { false } }
}
