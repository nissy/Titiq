// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// A successful setMarkedText call is not the acceptance of an Undo.
// A declined preview may still leave a mark that needs to be finished.
struct UndoMarkResult: Equatable, Sendable {
    var accepted = false
    var onFailure: String?
    var inferredCaret: DocumentRange?
}

extension HostAdapter {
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
        return checkUndoMark(client, text: text, range: range, cursor: cursor,
                             previous: previous, committed: original, caret: prior,
                             current: current)
    }

    private static func checkUndoMark(_ client: AnyObject, text: String, range: DocumentRange,
                                      cursor: MarkedRange, previous: DocumentRange?,
                                      committed: String, caret: DocumentRange,
                                      current: () -> Bool) -> UndoMarkResult {
        guard current() else { return .init() }
        let report = mark(in: client)
        guard current() else { return .init() }
        let marked: Bool
        var inferred: DocumentRange?
        var selection: ObservedRange?
        if case .value(let actual) = report, actual.length > 0 {
            marked = true
            guard actual.length == range.length else { return .init() }
            if actual.location != range.location {
                guard actual.location == previous?.location || actual.location == range.end else { return .init() }
                inferred = DocumentRange(location: actual.location, length: 0)
                guard case .value(let selected) = Self.selected(client), current() else {
                    return .init(inferredCaret: inferred)
                }
                guard EditProof.identifies(range, mark: actual, selection: selected,
                                           previousCaret: previous) else { return .init() }
                selection = .value(selected)
            }
        } else {
            marked = false
            guard case .value(let anchor) = selected(client), current(), anchor.length == 0,
                  anchor.location == range.end || anchor.location == range.location + cursor.location
            else { return .init() }
            selection = .value(anchor)
        }
        func stable() -> Bool {
            guard current() else { return false }
            if marked { return mark(in: client) == report && current() }
            return selected(client) == selection && current()
        }
        let read = readText(client, range: range, text: text,
                            knownLength: committed.utf16.count, stable: stable)
        if read == .contradicted { return .init() }
        let actual = read.string
        if let inferred {
            guard actual != nil, current(), selected(client) == selection, stable() else {
                return .init(inferredCaret: inferred)
            }
        }
        guard let actual else {
            // Some clients withhold the marked substring. An exact, stable
            // mark still acknowledges the edit but cannot authorize rollback.
            return .init(accepted: marked && stable())
        }
        guard actual.utf16.elementsEqual(text.utf16) else {
            return .init(onFailure: marked ? actual : nil)
        }
        if !marked && selection == .value(caret) {
            if text.utf16.elementsEqual(committed.utf16) { return .init(onFailure: actual) }
            if text.utf16.starts(with: committed.utf16) || committed.utf16.starts(with: text.utf16) {
                return .init()
            }
        }
        return .init(accepted: true, onFailure: committed, inferredCaret: inferred)
    }

    // An expired ID or a failed UNDO requires the *same* acceptance check
    // again. Never overwrite an edit the client made during the request.
    static func rollbackDestination(_ plan: WritePlan, client: AnyObject,
                                    current: () -> Bool) -> Observation? {
        guard let (original, cursor) = plan.undoRollback, let anchor = plan.anchor,
              let preview = anchor.priorText, case .commit(let replacement) = plan.action
        else { return nil }
        let state = checkUndoMark(client, text: preview, range: anchor.original, cursor: cursor,
                                  previous: anchor.priorSelection, committed: original.text,
                                  caret: original.caret, current: current)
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

    func undoWritten(_ plan: WritePlan, _ outcome: WriteOutcome, _ frame: InputContext,
                     then next: FollowUp, original: Committed?, receipt: AppliedCommit?) -> Step {
        if plan.undoRollback != nil {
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
            return send(.undo(original.id), frame, approving: original)
        }
        if result.inferredCaret == nil { mark.releaseOriginal() }
        guard let replacement = result.onFailure else {
            recover(mark)
            return finish(frame)
        }
        recover(mark)
        return rollback(frame, original, disconnected: false, replacement: replacement)
    }

    func rollback(_ frame: InputContext, _ original: Committed, disconnected: Bool,
                  replacement: String? = nil) -> Step {
        guard let mark = phase.mark, let span = mark.range else { return finish(frame) }
        let anchor = WriteAnchor(original: span, documentLength: nil, commitCursorOffset: 0,
                                 priorText: mark.text, priorSelection: mark.previousCaret)
        var plan = WritePlan(token: frame.token, ordinal: WriteOrdinal(number()), protection: facts.protection,
                             target: .selection(span), action: .commit(replacement ?? original.text), anchor: anchor)
        plan.undoRollback = (original, mark.selection)
        return propose(plan, frame, then: disconnected ? .reset : .finish)
    }
}
