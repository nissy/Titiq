// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

extension Core {
    func interruptionTarget(_ plan: WritePlan, _ prior: EditPhase, _ frame: InputContext) -> EditPhase {
        if case .cursor = frame.trigger { return prior }
        switch plan.action {
        case .mark(let text, let selection):
            stageCandidates(text.isEmpty ? nil : facts.reply)
            reservation = nil
            if text.isEmpty { return .idle(nil) }
            let preview = plan.verification == .undoPreview ? prior.undoTarget : nil
            let mark = makeMark(text, selection, plan.styling, plan.expectedChange, frame, preview)
            return preview == nil ? .editing(mark) : .recovering(mark)
        case .commit(let text):
            if plan.recovery != nil || plan.undoRollback != nil { return prior }
            guard let suffix = plan.suffix else {
                return prior.mark.map(EditPhase.recovering) ?? .idle(nil)
            }
            guard let change = plan.expectedChange,
                  capabilities.contains([.selectedRange, .surroundingText]),
                  !plan.requiresDocumentLength || change.documentLength != nil,
                  let prefix = SelectedText(range: change.written, text: text) else {
                return .remainder(nil)
            }
            return .remainder(Remainder(prefix: prefix, caret: change.selection,
                                        text: suffix.text, selection: suffix.selection,
                                        styling: plan.styling, documentLength: change.documentLength))
        }
    }

    func beginSplit(_ first: String, _ rest: String, _ selection: MarkedRange,
                    _ reply: Reply, _ frame: InputContext) -> Step {
        facts.reply = reply
        return write(.commit(first), frame, then: .present, suffix: (rest, selection))
    }

    private func afterPrefix(_ outcome: WriteOutcome, _ frame: InputContext) -> Step {
        facts.typingTarget = nil
        guard outcome == .confirmed || outcome == .replacedExactMark,
              case .remainder(let pending?) = phase else {
            return deferRemainder(frame)
        }
        // The replacement evidence belongs to this call, never to resumeRemainder.
        return write(.mark(pending.text, selection: pending.selection), frame, then: .present,
                     afterExactMark: outcome == .replacedExactMark)
    }

    private func deferRemainder(_ frame: InputContext) -> Step {
        facts.reply = nil
        if candidate != nil { return present(frame) }
        if reservation != nil { return schedule(frame) }
        return finish(frame)
    }

    func resumeRemainder(_ frame: InputContext) -> Step {
        guard case .remainder(let pending?) = phase, facts.protection == .normal,
              frame.key != .unmapped, facts.selection == pending.caret else { return discardRemainder(frame) }
        return write(.mark(pending.text, selection: pending.selection), frame, then: .route)
    }

    private func discardRemainder(_ frame: InputContext) -> Step {
        // Native navigation can put the caret back. Any other unhandled
        // action can change the text without changing the document length.
        if frame.key == .arrow, case .remainder(.some) = phase {
            frame.disposition = .passThrough
            return finish(frame)
        }
        if case .mode = frame.trigger { return reset(frame, then: .route) }
        switch frame.key {
        case .escape: return reset(frame, then: .finish)
        case .character, .shiftCharacter, .backslash:
            facts.selection = nil
            return reset(frame, then: .observeFreshKey)
        case .eisu, .kana: return reset(frame, then: .route)
        case nil, .space, .return, .delete, .other, .directCommand, .tab, .unmapped, .arrow:
            frame.disposition = .passThrough
            return reset(frame, then: .finish)
        }
    }

    // Resolve a target anew for each step. A reported location at the end of
    // a mark must never replace the original anchor.
    func write(_ action: WriteAction, _ frame: InputContext, then next: FollowUp,
               suffix: (String, MarkedRange)? = nil, preview: Committed? = nil,
               afterExactMark: Bool = false) -> Step {
        let old = phase.mark
        let origin: DocumentRange?
        let target: WriteTarget
        var priorText: String?
        var priorSelection = facts.selection
        var prefix: SelectedText?
        var documentLength: Int?
        if case .remainder(let rest?) = phase {
            target = .selection(rest.caret)
            origin = rest.caret
            priorSelection = rest.caret
            prefix = rest.prefix
            documentLength = rest.documentLength
        } else if let fresh = facts.typingTarget {
            target = .selection(fresh.range)
            origin = fresh.range
            priorText = fresh.text
            priorSelection = fresh.range
        } else if let preview {
            target = .selection(preview.span)
            origin = preview.span
            priorText = preview.text
            priorSelection = preview.caret
        } else if let selected = facts.selected {
            target = .selection(selected.range)
            origin = selected.range
            priorText = selected.text
            priorSelection = selected.range
        } else if let mark = old {
            origin = mark.range
            target = origin.map(WriteTarget.mark) ?? .implicitMark(length: mark.text.utf16.count)
            priorText = mark.text
            priorSelection = mark.previousCaret
        } else {
            origin = facts.selection
            target = .noMark
        }
        if suffix != nil, case .commit(let text) = action, let origin,
           WritePlan.needsLength(text, at: origin, replacing: old?.text) {
            documentLength = facts.documentLength
        }
        let anchor = origin.map {
            WriteAnchor(original: $0, documentLength: documentLength,
                        commitCursorOffset: facts.reply?.result?.cursorOffset ?? 0,
                        priorText: priorText, priorSelection: priorSelection,
                        knownLength: old?.knownLength, prefix: prefix)
        }
        var plan = WritePlan(token: frame.token, ordinal: WriteOrdinal(number()),
                             protection: facts.protection, target: target, action: action,
                             anchor: anchor)
        plan.suffix = suffix
        if let fresh = facts.typingTarget { plan.recovery = .typing(fresh) }
        if case .commit = action, facts.reply?.privateInput != true {
            plan.undoID = facts.reply?.result?.undoID
        }
        if case .cursor = frame.trigger {
            plan.styling = old?.styling ?? .plain
        } else if case .remainder(let pending?) = phase {
            plan.styling = pending.styling
            if afterExactMark { plan.verification = .afterExactMark }
        } else {
            plan.styling = MarkStyle(facts.reply)
            if preview != nil {
                plan.verification = .undoPreview
            } else if facts.selected == nil {
                switch phase {
                case .idle: plan.verification = .initial
                case .editing(let prior) where !prior.anchored: plan.verification = .continuing
                case .editing, .away, .recovering, .remainder: break
                }
            }
        }
        return propose(plan, frame, then: next)
    }

    func written(_ plan: WritePlan, _ outcome: WriteOutcome, _ frame: InputContext,
                 then next: FollowUp, original: Committed?) -> Step {
        if let step = recoveryWritten(plan, outcome, frame) { return step }
        if case .cursor = frame.trigger { return finish(frame) }
        if plan.verification == .undoPreview || plan.undoRollback != nil {
            return undoWritten(plan, outcome, frame, then: next, original: original)
        }
        if plan.splitPrefix,
           outcome == .confirmed || outcome == .replacedExactMark ||
           outcome == .targetChanged || outcome == .unlocatedPrefix {
            return afterPrefix(outcome, frame)
        }
        if plan.anchor?.prefix != nil, outcome == .notAttempted {
            if case .route = next { return discardRemainder(frame) }
            return deferRemainder(frame)
        }
        let change = plan.expectedChange
        guard outcome == .confirmed || outcome == .insertedAtEnd || outcome == .unlocatedPrefix else {
            // The permit publishes the offered mark before setMarkedText. An
            // uncertain result must never make the same write retryable.
            if let mark = phase.mark {
                recover(mark)
            } else {
                ended(.sessionReset)
            }
            return discardSession(frame)
        }
        facts.retryTap = false
        switch plan.action {
        case .commit(let text):
            advanceContext()
            var target: Committed?
            if let change, let id = plan.undoID, outcome != .unlocatedPrefix, !text.isEmpty,
               let caret = DocumentRange(location: outcome == .insertedAtEnd ? change.written.end
                                                                             : change.selection.location,
                                         length: 0) {
                target = Committed(id: id, text: text, span: change.written,
                                   caret: caret, cursorOffset: facts.reply?.result?.cursorOffset ?? 0)
            }
            ended(.confirmedCommit(target))
        case .mark: break
        }
        facts.selection = change?.selection
        if case .route = next, plan.anchor?.prefix != nil, let length = facts.documentLength,
           let change, change.documentLength == nil {
            let (updated, overflow) = length.addingReportingOverflow(change.written.length)
            facts.documentLength = overflow ? nil : updated
        } else {
            facts.documentLength = change?.documentLength
        }
        return advance(frame, next)
    }

    func makeMark(_ text: String, _ selection: MarkedRange, _ styling: MarkStyle,
                  _ change: ExpectedChange?, _ frame: InputContext, _ preview: Committed?) -> Mark {
        let id = phase.mark?.version.edit ?? EditID(number())
        return Mark(version: EditVersion(edit: id, revision: RevisionID(number())),
                    text: text, range: change?.written, protection: facts.protection,
                    selection: selection, styling: styling, anchored: preview != nil,
                    undo: preview.map { .preview($0, inferred: $0.caret) })
    }
}

extension WritePlan {
    // insertString:...split: needs the old document length only when the
    // prefix alone could match a document that the app left untouched.
    static func needsLength(_ prefix: String, at origin: DocumentRange, replacing old: String?) -> Bool {
        origin.length != prefix.utf16.count && (old?.utf16.starts(with: prefix.utf16) ?? true)
    }

    var requiresDocumentLength: Bool {
        guard case .commit(let text) = action, let anchor else { return false }
        let old: String?
        switch target {
        case .mark, .implicitMark: old = anchor.priorText
        default: old = nil
        }
        return Self.needsLength(text, at: anchor.original, replacing: old)
    }

    var isMark: Bool {
        if case .mark = action { return true }
        return false
    }
}
