// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

extension Core {
    // Resolve a target anew for each step. A reported location at the end of
    // a mark must never replace the original anchor.
    func write(_ action: WriteAction, _ op: Operation, then next: FollowUp) -> Step {
        let old = phase.mark
        let origin: DocumentRange?
        let target: WriteTarget
        var priorText: String?
        var priorSelection = op.selection
        var prefix: SelectedText?
        if case .remainder(let rest) = phase {
            target = .selection(rest.caret)
            origin = rest.caret
            priorSelection = rest.caret
            prefix = rest.prefix
        } else if let preview = op.preview {
            target = .selection(preview.span)
            origin = preview.span
            priorText = preview.text
            priorSelection = preview.caret
        } else if let selected = op.selected {
            target = .selection(selected.range)
            origin = selected.range
            priorText = selected.text
            priorSelection = selected.range
        } else if let mark = old {
            origin = mark.range
            target = origin.map(WriteTarget.mark) ?? .implicitMark(length: mark.text.utf16.count)
            priorText = mark.text
        } else {
            origin = op.selection
            target = .noMark
        }
        let anchor = origin.map {
            WriteAnchor(original: $0, documentLength: op.split != nil && op.documentLength != 0
                        ? op.documentLength : nil,
                        commitCursorOffset: op.reply?.result?.cursorOffset ?? 0,
                        priorText: priorText, priorSelection: priorSelection,
                        knownLength: old?.knownLength, prefix: prefix)
        }
        var plan = WritePlan(token: op.token, ordinal: WriteOrdinal(number()),
                             protection: op.protection, target: target, action: action,
                             anchor: anchor)
        // The place to write and the evidence needed before/after it are
        // different. Normal IMK edits have no synchronous read-back contract.
        if case .cursor = op.trigger {
            plan.styling = old?.styling ?? .plain
        } else if case .remainder(let pending) = phase {
            plan.styling = MarkStyle(pending.reply)
        } else {
            plan.styling = MarkStyle(op.reply)
            if op.preview != nil {
                plan.verification = .undoPreview
            } else if op.selected == nil {
                switch phase {
                case .idle: plan.verification = .initial
                case .editing(let prior) where !prior.anchored: plan.verification = .continuing
                case .editing, .away, .recovering, .remainder: break
                }
            }
        }
        op.next = next
        op.waiting = .writing(plan)
        return .perform(.write(plan))
    }

    func written(_ plan: WritePlan, _ outcome: WriteOutcome, _ op: Operation) -> Step {
        if case .cursor = op.trigger { return finish(op) }
        let change = plan.expectedChange
        let old = phase.mark
        guard outcome == .confirmed else {
            // Only a definitely unstarted suffix can be resumed. Never replay
            // an SDK call with an uncertain result.
            if case .remainder = phase, outcome == .notAttempted {
                if op.split == nil { return discardRemainder(op) }
                return finish(op)
            }
            if case .mark(let text, let selection) = plan.action, !text.isEmpty, outcome == .unconfirmed {
                phase = .recovering(makeMark(text, selection, plan.styling, change, op))
            } else if let old, outcome == .notAttempted {
                phase = .recovering(old)
            } else {
                phase = .idle
            }
            return discardSession(op)
        }
        op.retryTap = false
        switch plan.action {
        case .commit(let text):
            phase = .idle
            committed = nil
            if let change, let id = op.reply?.result?.undoID,
               op.protection == .normal, op.reply?.privateInput != true {
                committed = Committed(id: id, text: text, span: change.written,
                                      caret: change.selection,
                                      cursorOffset: op.reply?.result?.cursorOffset ?? 0)
            }
            op.selection = change?.selection
            op.documentLength = change?.documentLength
            if let split = op.split {
                guard let change, change.written == split.prefix.range else {
                    return discardSession(op)
                }
                let pending = Remainder(prefix: split.prefix, caret: change.selection,
                                        text: split.text, selection: split.selection, reply: split.reply)
                phase = .remainder(pending)
                return write(.mark(pending.text, selection: pending.selection), op, then: .present)
            }
            revision &+= 1
        case .mark(let text, let selection):
            if op.preview == nil { committed = nil }
            phase = text.isEmpty ? .idle : .editing(makeMark(text, selection, plan.styling, change, op))
            op.selection = change?.selection
            op.documentLength = change?.documentLength
        }
        return advance(op)
    }

    func makeMark(_ text: String, _ selection: MarkedRange, _ styling: MarkStyle, _ change: ExpectedChange?, _ op: Operation) -> Mark {
        let id = phase.mark?.version.edit ?? EditID(number())
        return Mark(version: EditVersion(edit: id, revision: RevisionID(number())),
                    text: text, range: change?.written, protection: op.protection,
                    knownLength: op.preview?.span.length,
                    previousCaret: op.preview?.caret, selection: selection, styling: styling,
                    anchored: op.preview != nil)
    }
}
