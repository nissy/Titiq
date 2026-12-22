// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// A successful setMarkedText call is not the acceptance of an Undo.
// A declined preview may still leave a mark that needs to be finished.
struct UndoMarkResult: Equatable, Sendable {
    var accepted = false
    var onFailure: String?
    var inferredCaret: DocumentRange?
    var insertedLength: Int?
}

// The preview as it was written, and the caret an offset mark may start at:
// the commit's, if the field reported its old mark there before the write, or
// the one inferred when the preview was checked. It proves no place.
private struct UndoPreview {
    let range: DocumentRange
    let text: String
    let cursor: MarkedRange
    let previousCaret: DocumentRange?
}

// The commit the preview takes back.
private struct UndoneCommit {
    let text: String
    let caret: DocumentRange
}

// What the field reported when the preview was found. The mark, or with no
// mark the selection, must stay the same while the text is read; an offset
// mark's selection is compared once more after it. `inferred` is made from
// the report of an offset mark.
private struct UndoSight {
    let report: ObservedRange
    let selection: ObservedRange?
    let inferred: DocumentRange?
    var marked: Bool {
        guard case .value(let mark) = report else { return false }
        return mark.length > 0
    }
}

extension HostAdapter {
    // Query before checking the selection and text because length can reenter.
    func previewLength(_ plan: WritePlan, client: AnyObject, current: () -> Bool) -> Int? {
        guard plan.verification == .undoPreview, let span = plan.anchor?.original,
              case .value(let length) = documentLength(client, current: current),
              length >= span.end else { return nil }
        return length
    }

    // A field may insert the preview at the caret instead of replacing the
    // commit. Even an exact mark can then be wrong (caret at the word start).
    func verifyPreview(_ plan: WritePlan, before: Observation, length: Int?,
                       client: AnyObject, current: () -> Bool) -> UndoMarkResult {
        guard let length, let span = plan.anchor?.original, let written = plan.expectedChange?.written,
              case .value(let after) = documentLength(client, current: current) else { return .init() }
        if after - length != written.length - span.length {
            guard after - length == written.length else { return .init() }
            return .init(insertedLength: after)
        }
        return Self.checkUndoMark(plan, client: client, before: before, current: current)
    }

    // The new permit covers only the extra mark. Check the whole original
    // spelling on both sides of the insertion, including a caret inside it.
    func undoDestination(_ plan: WritePlan, client: AnyObject, current: () -> Bool) -> Observation? {
        guard case .commit("") = plan.action else {
            return Self.rollbackDestination(plan, client: client, current: current)
        }
        guard let (original, cursor) = plan.undoRollback, let anchor = plan.anchor,
              let length = anchor.documentLength, let text = anchor.priorText,
              case .selection(let mark) = plan.target, mark == anchor.original,
              mark.location == original.caret.location, mark.length == text.utf16.count,
              let span = DocumentRange(location: original.span.location,
                                       length: original.span.length + mark.length),
              span.end <= length, mark.location >= span.location, mark.end <= span.end,
              let selection = DocumentRange(location: mark.location + cursor.location, length: cursor.length)
        else { return nil }
        func stable() -> Bool {
            current() && Self.selected(client) == .value(selection)
                && current() && Self.mark(in: client) == .value(mark) && current()
        }
        var units = Array(original.text.utf16)
        units.insert(contentsOf: text.utf16, at: mark.location - span.location)
        // A length query can itself change the text. Read the spelling last.
        guard documentLength(client, current: current) == .value(length),
              let actual = Self.readText(client, range: span, text: String(decoding: units, as: UTF16.self),
                                         knownLength: original.span.length, stable: stable).string,
              actual.utf16.elementsEqual(units) else { return nil }
        return .normal(mark: .value(mark), selection: .value(selection))
    }

    // CheckUndoMark. Only a changed report matching the old caret or the
    // verified new end can identify an offset mark. Read at the original
    // location, never at that reported offset (the next word may be equal).
    static func checkUndoMark(_ plan: WritePlan, client: AnyObject, before: Observation,
                              current: () -> Bool) -> UndoMarkResult {
        guard let anchor = plan.anchor, let original = anchor.priorText,
              let prior = anchor.priorSelection, let range = plan.expectedChange?.written,
              case .mark(let text, let cursor) = plan.action else { return .init() }
        let previous: DocumentRange?
        if case .normal(.value(let old), _) = before, old == prior { previous = prior } else { previous = nil }
        return checkUndoMark(client, UndoPreview(range: range, text: text, cursor: cursor, previousCaret: previous),
                             of: UndoneCommit(text: original, caret: prior), current: current)
    }

    private static func checkUndoMark(_ client: AnyObject, _ preview: UndoPreview, of commit: UndoneCommit,
                                      current: () -> Bool) -> UndoMarkResult {
        let sight: UndoSight
        switch findPreview(client, preview, current: current) {
        case .found(let value): sight = value
        case .lost(let result): return result
        }
        func stable() -> Bool {
            guard current() else { return false }
            if sight.marked { return mark(in: client) == sight.report && current() }
            return selected(client) == sight.selection && current()
        }
        let read = readText(client, range: preview.range, text: preview.text,
                            knownLength: commit.text.utf16.count, stable: stable)
        if read == .contradicted { return .init() }
        if let inferred = sight.inferred {
            guard read.string != nil, current(), selected(client) == sight.selection, stable() else {
                return .init(inferredCaret: inferred)
            }
        }
        guard let actual = read.string else {
            // Some clients withhold the marked substring. An exact, stable
            // mark still acknowledges the edit but cannot authorize rollback.
            return .init(accepted: sight.marked && stable())
        }
        return judge(actual, sight, preview, of: commit)
    }

    private enum Finding {
        case found(UndoSight), lost(UndoMarkResult)
    }

    // Where the preview may be, before its text is read: at a mark, at its
    // place or at a reported offset, or with no mark, by a caret it could leave.
    private static func findPreview(_ client: AnyObject, _ preview: UndoPreview, current: () -> Bool) -> Finding {
        let range = preview.range
        guard current() else { return .lost(.init()) }
        let report = mark(in: client)
        guard current() else { return .lost(.init()) }
        guard case .value(let actual) = report, actual.length > 0 else {
            guard case .value(let caret) = selected(client), current(), caret.length == 0,
                  caret.location == range.end || caret.location == range.location + preview.cursor.location
            else { return .lost(.init()) }
            return .found(UndoSight(report: report, selection: .value(caret), inferred: nil))
        }
        guard actual.length == range.length else { return .lost(.init()) }
        if actual.location == range.location {
            return .found(UndoSight(report: report, selection: nil, inferred: nil))
        }
        guard actual.location == preview.previousCaret?.location || actual.location == range.end else {
            return .lost(.init())
        }
        let inferred = DocumentRange(location: actual.location, length: 0)
        guard case .value(let selection) = selected(client), current() else {
            return .lost(.init(inferredCaret: inferred))
        }
        guard EditProof.identifies(range, mark: actual, selection: selection, previousCaret: preview.previousCaret)
        else { return .lost(.init()) }
        return .found(UndoSight(report: report, selection: .value(selection), inferred: inferred))
    }

    // What the text read there decides: whether the preview was accepted,
    // and, apart from that, which text a rollback may put back over it.
    private static func judge(_ actual: String, _ sight: UndoSight, _ preview: UndoPreview,
                              of commit: UndoneCommit) -> UndoMarkResult {
        guard actual.utf16.elementsEqual(preview.text.utf16) else {
            return .init(onFailure: sight.marked ? actual : nil)
        }
        if !sight.marked && sight.selection == .value(commit.caret) {
            if preview.text.utf16.elementsEqual(commit.text.utf16) { return .init(onFailure: actual) }
            if preview.text.utf16.starts(with: commit.text.utf16)
                || commit.text.utf16.starts(with: preview.text.utf16) {
                return .init()
            }
        }
        return .init(accepted: true, onFailure: commit.text, inferredCaret: sight.inferred)
    }

    // An expired ID or a failed UNDO requires the *same* acceptance check
    // again. Never overwrite an edit the client made during the request.
    static func rollbackDestination(_ plan: WritePlan, client: AnyObject,
                                    current: () -> Bool) -> Observation? {
        guard let (original, cursor) = plan.undoRollback, let anchor = plan.anchor,
              let preview = anchor.priorText, case .commit(let replacement) = plan.action
        else { return nil }
        let shown = UndoPreview(range: anchor.original, text: preview, cursor: cursor,
                                previousCaret: anchor.priorSelection)
        let state = checkUndoMark(client, shown, of: UndoneCommit(text: original.text, caret: original.caret),
                                  current: current)
        guard let fallback = state.onFailure, fallback.utf16.elementsEqual(replacement.utf16),
              current() else { return nil }
        return .normal(mark: .unavailable, selection: .unavailable)
    }
}

extension Core {
    func undo(_ frame: InputContext) -> Step {
        guard case .idle = phase, facts.privacy == .normal, let target = phase.undoTarget,
              facts.selection == target.caret else { return finish(frame) }
        return check(.commit(range: target.span, text: target.text, selection: target.caret),
                     .beforeUndo, frame)
    }

    func preview(_ reply: Reply, _ frame: InputContext) -> Step {
        guard let target = phase.undoTarget, target.matches(reply) else {
            return finish(frame)
        }
        facts.reply = reply
        return check(.commit(range: target.span, text: target.text, selection: target.caret),
                     .afterPreview, frame)
    }

    // The text a failed Undo puts back was written (the commit, or what the
    // field showed instead), or the mark stays for recovery.
    func rollbackWritten(_ frame: InputContext, then next: FollowUp, receipt: AppliedCommit?) -> Step {
        if let receipt {
            commitApplied(receipt)
            releasePresentation()
        } else if var mark = phase.mark {
            mark.anchored = true
            mark.releaseOriginal()
            recover(mark)
        }
        if case .reset = next { return discardSession(frame) }
        return finish(frame)
    }

    func undoWritten(_ outcome: WriteOutcome, _ frame: InputContext, original: Committed?) -> Step {
        guard outcome.attempted, var mark = phase.mark, let original else {
            return finish(frame)
        }
        let result: UndoMarkResult
        switch outcome {
        case .undo(let state): result = state
        case .confirmed: result = .init(accepted: true)
        default: result = .init()
        }
        mark.undo = .preview(original, inferred: result.inferredCaret)
        mark.anchored = !result.accepted || result.inferredCaret != nil
        // A key passed to the application meanwhile may have changed the
        // field. Send no UNDO and write nothing now. Recovery puts the word
        // back only while this mark is still ours and unchanged.
        guard continues(frame) else {
            mark.anchored = true
            recover(mark)
            return finish(frame)
        }
        if result.accepted {
            recover(mark)
            facts.retryTap = false
            return send(.undo(original.id), frame)
        }
        if result.inferredCaret == nil { mark.releaseOriginal() }
        if let length = result.insertedLength {
            recover(mark)
            return rollback(frame, original, disconnected: false, replacement: "", insertedLength: length)
        }
        guard let replacement = result.onFailure else {
            recover(mark)
            return finish(frame)
        }
        recover(mark)
        return rollback(frame, original, disconnected: false, replacement: replacement)
    }

    func rollback(_ frame: InputContext, _ original: Committed, disconnected: Bool,
                  replacement: String? = nil, insertedLength: Int? = nil) -> Step {
        guard let mark = phase.mark, var span = mark.range else { return finish(frame) }
        if insertedLength != nil {
            guard let extra = DocumentRange(location: original.caret.location, length: span.length)
            else { return finish(frame) }
            span = extra
        }
        facts.fallOutOfStep()
        let anchor = WriteAnchor(original: span, documentLength: insertedLength, commitCursorOffset: 0,
                                 priorText: mark.text, priorSelection: mark.previousCaret)
        var plan = WritePlan(token: frame.token, ordinal: WriteOrdinal(number()), protection: facts.protection,
                             target: .selection(span), action: .commit(replacement ?? original.text), anchor: anchor)
        var cursor = mark.selection
        if insertedLength != nil, mark.styling.unspecifiedSelection {
            // Live conversion leaves the selection to the host. Only the end
            // caret is evidence for removing an unwanted insertion here.
            guard let end = MarkedRange(location: span.length, length: 0, in: mark.text)
            else { return finish(frame) }
            cursor = end
        }
        plan.undoRollback = (original, cursor)
        return propose(plan, frame, then: disconnected ? .reset : .finish)
    }
}
