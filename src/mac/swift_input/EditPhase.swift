// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqSplitMark

// What an edit holds, as the read-only document view: its mark, the commit
// Undo may take back, and a split's remainder (EditPhase). Core changes it
// only through EditStage (InputState.swift).
struct Mark {
    let version: EditVersion
    let text: String
    var place: MarkPlace
    enum Continuity { case unknown, tracked(tail: Int?, previous: Set<Int>), interrupted }
    var continuity = Continuity.unknown
    let protection: Protection
    let selection: MarkedRange
    let styling: MarkStyle
    // Why it is read again, where it was written, before it ends. The
    // converter has nothing of it, which says nothing of what the field shows;
    // or the application may have changed it.
    enum Anchoring { case none, unsent, doubted }
    private(set) var anchoring: Anchoring
    var anchored: Bool {
        get { anchoring != .none }
        set { anchoring = newValue ? .doubted : .none }
    }
    mutating func anchorUnsent() { if anchoring == .none { anchoring = .unsent } }
    var undo: UndoEvidence?
    // Where the field reported this mark as its text was last read and found
    // to be ours. Some fields (TextEdit after an undo) report another start
    // than the mark's own: while that start stays, the mark did not move (#499).
    var provenStart: Int?
    // It was written, or was held, while its field was protected: no key is
    // stopped for it (#401). Its place says nothing of this, as the second
    // word of a split has none in any field.
    var metProtection: Bool
    // held: UTF-16 units at the start of the text that the session already
    // committed in this same edit, still marked because the field cannot
    // locate the rest (#211, #214, #348). A new edit or another destination
    // never carries them.
    var held = 0
    // A key was stopped while this mark could not be settled
    // (Core.leaveUnsettled). It ends with the mark: a new one is made without it.
    var stopped = false
    // The user left the field with this mark (Core.leaveOwner). It goes on
    // only once its text was read again where it was (continuingChecked).
    // Meanwhile the field showed the mark with its selection, without one,
    // or neither.
    enum Absence { case unseen, kept, lost }
    var absence: Absence?
    // The field answers the document length 0: what it reports of the place
    // of this mark may be a copy. wordStart: where its caret said last that
    // the word begins, before any click, and how far past it the application
    // may have moved the word since; written: nothing but its first write has
    // been made.
    var silentField = false
    enum WordStart: Equatable { case written, unseen, seen(Int, moved: Int = 0) }
    var wordStart = WordStart.written
    // It shows letters the converter has not had (Unsent.swift).
    var unsent: HoldID?
    // How far the caret was last seen from where the mark as it was reported has
    // it. Chrome reports the mark from a copy of the caret, but the caret itself.
    // Nil: a key may have been typed there since.
    var drift: Int? = 0
    // So many keys the application may have typed over it, and still report
    // it, or before it (KeyTime).
    var overtyped = 0
    // A click, or a write not confirmed: the selection may be the user's own.
    var questioned = false
    // A split found this mark still open before writing its rest. The
    // permission to try finishing it expires before the protection does.
    enum Refusal { case retry, wait }
    var refusal: Refusal?

    mutating func forbidRetry() {
        if refusal != nil { refusal = .wait }
    }

    init(version: EditVersion, text: String, range: DocumentRange?, protection: Protection, selection: MarkedRange,
         styling: MarkStyle, anchored: Bool, undo: UndoEvidence? = nil) {
        self.version = version
        self.text = text
        place = range.map(MarkPlace.reported) ?? .unknown(.never)
        self.protection = protection
        self.selection = selection
        self.styling = styling
        anchoring = anchored ? .doubted : .none
        self.undo = undo
        metProtection = protection == .protected
    }

    // Measured only with the caret at the end.
    func drift(_ report: ObservedRange, _ caret: DocumentRange) -> Int? {
        guard case .value(let shown) = report, shown.length == text.utf16.count,
              selection.length == 0, selection.location == shown.length, caret.length == 0 else { return nil }
        return caret.location - shown.location - selection.location
    }

    var range: DocumentRange? { place.range }
    var left: Bool { absence != nil }
    mutating func leave() {
        forbidRetry()
        if absence != .lost { absence = .unseen }
    }
    var unplaced: MarkPlace.Unplaced { place.unplaced }
    var heldText: String { String(decoding: text.utf16.prefix(held), as: UTF16.self) }

    // It met protection, or its reading was taken from the session (#258).
    mutating func allowUnplaced() {
        if case .unknown(.never) = place { place = .unknown(.once) }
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

    // A refused split still protects its original mark.
    func changingMark(_ change: (inout Mark) -> Void) -> EditPhase {
        switch self {
        case .editing(var mark):
            change(&mark)
            return .editing(mark)
        case .away(var mark):
            change(&mark)
            return .away(mark)
        case .recovering(var mark):
            change(&mark)
            return .recovering(mark)
        case .remainder(let rest, var wait):
            guard var original = wait.mark, original.refusal != nil else { return self }
            change(&original)
            wait.mark = original
            return .remainder(rest, wait)
        case .idle: return self
        }
    }

    var stoppingKey: EditPhase {
        if case .remainder(let rest, let wait) = self {
            return .remainder(rest, RestWait(stopped: true, mark: wait.mark))
        }
        return changingMark { $0.stopped = true }
    }

    var requiringProof: EditPhase {
        let away = if case .away = self { true } else { false }
        return changingMark {
            $0.questioned = true
            $0.forbidRetry()
            guard !away else { return }
            $0.anchored = true
            $0.provenStart = nil
        }
    }

    var meetingProtection: EditPhase {
        changingMark {
            $0.metProtection = true
            $0.forbidRetry()
            $0.allowUnplaced()
        }
    }

    // What an ended hold of the field leaves. A second activation of the
    // field still held ends it too, but the user went nowhere.
    func afterLeaving(departing: Bool) -> EditPhase {
        switch self {
        case .editing(var mark), .away(var mark):
            mark.provenStart = nil
            if departing { mark.leave() }
            return .away(mark)
        case .recovering(var mark):
            mark.anchored = true
            mark.provenStart = nil
            if departing { mark.leave() }
            return .recovering(mark)
        case .idle: return .idle(.unknown)
        case .remainder(let rest, var wait):
            if departing { wait.mark?.leave() }
            return .remainder(rest, wait)
        }
    }
}

extension EditPhase {
    var isEditing: Bool { if case .editing = self { true } else { false } }
    var isIdle: Bool { if case .idle = self { true } else { false } }
    var isRecovering: Bool { if case .recovering = self { true } else { false } }
}
