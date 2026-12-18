// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqSplitMark

extension Core {
    func interruptionTarget(_ plan: WritePlan, _ prior: EditPhase, _ frame: InputContext) -> EditPhase {
        if case .cursor = frame.trigger { return prior }
        switch plan.action {
        case .mark(let text, let selection):
            stageCandidates(text.isEmpty ? nil : facts.reply)
            reservation = nil
            if text.isEmpty { return .idle(nil) }
            let preview = plan.verification == .undoPreview ? prior.undoTarget : nil
            let edit: EditID?
            if case .remainder(let pending?) = prior {
                edit = pending.edit
            } else {
                edit = plan.immediate?.edit ?? prior.mark?.version.edit
            }
            var mark = makeMark(text, selection, plan.styling, plan.expectedChange, edit, preview)
            mark.held = plan.held
            return preview == nil ? .editing(mark) : .recovering(mark)
        case .commit(let text):
            if plan.recovery != nil || plan.undoRollback != nil { return prior }
            guard let suffix = plan.suffix else {
                return prior.mark.map(EditPhase.recovering) ?? .idle(nil)
            }
            guard suffix.destination.path == .located,
                  let change = plan.expectedChange,
                  !plan.requiresDocumentLength || change.documentLength != nil,
                  let prefix = SelectedText(range: change.written, text: text) else {
                return .remainder(nil)
            }
            return .remainder(Remainder(edit: suffix.destination.edit, prefix: prefix, caret: change.selection,
                                        text: suffix.text, selection: suffix.selection,
                                        styling: plan.styling, documentLength: change.documentLength))
        }
    }

    func beginSplit(_ first: String, _ rest: String, _ selection: MarkedRange,
                    _ reply: Reply, _ frame: InputContext, held: Int = 0) -> Step {
        facts.reply = reply
        let fresh = reply.replayKeyAfterCommit == true
        let edit = fresh ? EditID(number()) : (phase.mark?.version.edit ?? EditID(number()))
        let suffix = WritePlan.Suffix(text: rest, selection: selection,
                                      destination: .init(edit: edit, path: facts.splitPath))
        return write(.commit(first), frame, then: .present, suffix: suffix, held: held)
    }

    private func afterPrefix(_ plan: WritePlan, _ outcome: WriteOutcome, _ frame: InputContext) -> Step {
        facts.typingTarget = nil
        if let suffix = plan.suffix,
           TitiqSplitUsesImmediate(suffix.destination.path),
           outcome == .confirmed, case .remainder(nil) = phase {
            // The original field excluded one query. Only this synchronous
            // continuation can use the limited destination, never a retry.
            let caret = suffix.destination.path == .caret ? plan.expectedChange?.selection : nil
            if suffix.destination.path == .caret && caret == nil { return deferRemainder(frame) }
            let anchor = caret.map {
                WriteAnchor(original: $0, documentLength: nil, commitCursorOffset: 0,
                            priorText: nil, priorSelection: $0, knownLength: nil, prefix: nil)
            }
            var next = WritePlan(token: frame.token, ordinal: WriteOrdinal(number()),
                                protection: plan.protection, target: caret.map(WriteTarget.selection) ?? .noMark,
                                action: .mark(suffix.text, selection: suffix.selection), anchor: anchor)
            next.styling = plan.styling
            next.split = .immediate(suffix.destination)
            return propose(next, frame, then: .present)
        }
        guard case .prefix(let origin) = outcome, case .remainder(let pending?) = phase else {
            return deferRemainder(frame)
        }
        // The replacement evidence belongs to this call, never to resumeRemainder.
        return write(.mark(pending.text, selection: pending.selection), frame, then: .present,
                     splitOrigin: origin)
    }

    private func deferRemainder(_ frame: InputContext) -> Step {
        facts.reply = nil
        if candidate != nil { return present(frame) }
        if reservation != nil { return schedule(frame) }
        return finish(frame)
    }

    func resumeRemainder(_ frame: InputContext) -> Step {
        guard case .remainder(let pending?) = phase, facts.privacy == .normal,
              frame.key != .unmapped else { return discardRemainder(frame) }
        // An unreadable caret proves nothing yet. The check right before the
        // write decides, so both moments follow the same rule.
        if let caret = facts.selection, caret != pending.caret { return discardRemainder(frame) }
        return write(.mark(pending.text, selection: pending.selection), frame, then: .route)
    }

    // Nothing shows that the destination is wrong, only that it is unproven.
    // Escape, a new character and the mode keys still leave.
    private func holdRemainder(_ frame: InputContext) -> Step {
        if case .modifier = frame.trigger {
            frame.disposition = .passThrough
            return finish(frame)
        }
        switch frame.key {
        case .space, .return, .delete, .tab, .directCommand, .other: return finish(frame)
        case nil, .character, .shiftCharacter, .backslash, .escape, .eisu, .kana, .arrow, .unmapped:
            return discardRemainder(frame)
        }
    }

    // Resolve a target anew for each step. A reported location at the end of
    // a mark must never replace the original anchor.
    func write(_ action: WriteAction, _ frame: InputContext, then next: FollowUp,
               suffix: WritePlan.Suffix? = nil, preview: Committed? = nil,
               splitOrigin: TitiqSplitOrigin = .unknown, again: Bool = false, held: Int = 0) -> Step {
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
        // After protection changed, the write still records where it went,
        // but text and carets seen before the change neither verify it nor
        // move its caret, and it makes no Undo target (#257).
        let stale = facts.invalidated
        let anchor = origin.map {
            WriteAnchor(original: $0, documentLength: documentLength,
                        commitCursorOffset: stale ? 0 : facts.reply?.result?.cursorOffset ?? 0,
                        priorText: stale ? nil : priorText, priorSelection: stale ? nil : priorSelection,
                        knownLength: stale ? nil : old?.knownLength, prefix: prefix)
        }
        var plan = WritePlan(token: frame.token, ordinal: WriteOrdinal(number()),
                             protection: facts.protection, target: target, action: action,
                             anchor: anchor)
        plan.split = suffix.map(WritePlan.Split.prefix)
        plan.plannedAgain = again
        plan.held = held
        if let fresh = facts.typingTarget { plan.recovery = .typing(fresh) }
        if case .commit = action, facts.reply?.privateInput != true, !stale {
            plan.undoID = facts.reply?.result?.undoID
        }
        if case .cursor = frame.trigger {
            plan.styling = old?.styling ?? .plain
        } else if case .remainder(let pending?) = phase {
            plan.styling = pending.styling
            plan.splitOrigin = splitOrigin
        } else {
            plan.styling = held > 0 ? MarkStyle(MarkStyle(facts.reply), shiftedBy: held) : MarkStyle(facts.reply)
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

    // Protection overtook the write before it began. An ordinary write to a
    // mark whose place was never fixed, or with no mark, is planned once more under the new
    // protection, without the old evidence or an Undo (#257). Nothing is
    // sent again, and a write planned again is not planned a third time.
    // Parts of a split, an anchored mark, a recovery and Undo stop as before.
    private func planAgain(_ plan: WritePlan, _ frame: InputContext, then next: FollowUp) -> Step? {
        guard !plan.plannedAgain, plan.split == nil, !plan.splitMark, plan.recovery == nil,
              plan.undoRollback == nil, plan.verification != .undoPreview, facts.typingTarget == nil
        else { return nil }
        switch (phase, plan.target) {
        case (.editing(let mark), .mark), (.editing(let mark), .implicitMark):
            guard !mark.anchored else { return nil }
        case (.idle, .noMark): break
        default: return nil
        }
        invalidateAccess(plan.protection == .normal ? .protected : .normal)
        return write(plan.action, frame, then: next, again: true, held: plan.held)
    }

    func written(_ plan: WritePlan, _ outcome: WriteOutcome, _ frame: InputContext,
                 then next: FollowUp, original: Committed?, receipt: AppliedCommit? = nil) -> Step {
        if outcome == .protectionChanged, let step = planAgain(plan, frame, then: next) { return step }
        if let step = recoveryWritten(plan, outcome, frame, receipt: receipt) { return step }
        if case .cursor = frame.trigger { return finish(frame) }
        if plan.verification == .undoPreview || plan.undoRollback != nil {
            return undoWritten(plan, outcome, frame, then: next, original: original, receipt: receipt)
        }
        if plan.splitPrefix, outcome.attempted, outcome != .unconfirmed {
            return afterPrefix(plan, outcome, frame)
        }
        if plan.splitMark, !outcome.attempted {
            guard case .route = next else { return deferRemainder(frame) }
            return outcome == .unproven ? holdRemainder(frame) : discardRemainder(frame)
        }
        let change = plan.expectedChange
        guard outcome == .confirmed || outcome == .insertedAtEnd || outcome == .unlocatedPrefix else {
            // The permit publishes the offered mark before setMarkedText. An
            // uncertain result must never make the same write retryable.
            if let mark = phase.mark {
                recover(mark)
            }
            return discardSession(frame)
        }
        facts.retryTap = false
        switch plan.action {
        case .commit(let text):
            var target: Committed?
            // The session undoes only its last commit: with a held prefix,
            // the text after it at the end of what was written (#211).
            let units = Array(text.utf16)
            let last = String(decoding: units.dropFirst(min(plan.held, units.count)), as: UTF16.self)
            if let change, let id = plan.undoID, outcome != .unlocatedPrefix, !last.isEmpty,
               let span = DocumentRange(location: change.written.end - last.utf16.count,
                                        length: last.utf16.count),
               span.location >= change.written.location,
               let caret = DocumentRange(location: outcome == .insertedAtEnd ? change.written.end
                                                                             : change.selection.location,
                                         length: 0) {
                target = Committed(id: id, text: last, span: span,
                                   caret: caret, cursorOffset: facts.reply?.result?.cursorOffset ?? 0)
            }
            guard let receipt else { return discardSession(frame) }
            commitApplied(receipt, undo: target)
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
                  _ change: ExpectedChange?, _ edit: EditID?, _ preview: Committed?) -> Mark {
        let id = edit ?? EditID(number())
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
