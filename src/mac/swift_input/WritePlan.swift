// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqSplitMark

extension WritePlan {
    // Typing on in the mark the field shows, with nothing that came between.
    func goesOn(from prior: EditPhase) -> Bool {
        guard case .editing(let mark) = prior, !mark.anchored, case .mark(let text, _) = action else { return false }
        return !text.isEmpty && held == 0 && split == nil && !splitMark && recovery == nil && undoRollback == nil
            && verification == .continuing
    }
}

extension Core {
    func interruptionTarget(_ plan: WritePlan, _ prior: EditPhase, _ frame: InputContext) -> EditPhase {
        if case .cursor = frame.trigger { return prior }
        switch plan.action {
        case .mark(let text, let selection):
            stageCandidates(text.isEmpty ? nil : facts.reply)
            clearReservation()
            if text.isEmpty { return .idle(.unknown) }
            let mark = makeMark(plan, text, selection, after: prior)
            return mark.undo == nil ? .editing(mark) : .recovering(mark)
        case .commit(let text):
            if plan.recovery != nil, case .recovering(var mark) = prior, mark.unplaced == .once {
                mark.unplaced = .spent
                return .recovering(mark)
            }
            if plan.recovery != nil || plan.undoRollback != nil { return prior }
            guard let suffix = plan.suffix else {
                return prior.mark.map(EditPhase.recovering) ?? .idle(.unknown)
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

    // The mark this plan offers. It goes on with the edit it replaces, if
    // there is one, or the one its split was planned for.
    private func makeMark(_ plan: WritePlan, _ text: String, _ selection: MarkedRange,
                          after prior: EditPhase) -> Mark {
        let preview = plan.verification == .undoPreview ? prior.undoTarget : nil
        let edit: EditID?
        if case .remainder(let pending?) = prior {
            edit = pending.edit
        } else if plan.held > 0 && facts.reply?.replayKeyAfterCommit == true {
            // The prefix stays visible, but its candidates belong to the old edit.
            edit = nil
        } else {
            edit = plan.immediate?.edit ?? prior.mark?.version.edit
        }
        let id = edit ?? EditID(number())
        var mark = Mark(version: EditVersion(edit: id, revision: RevisionID(number())),
                        text: text, range: plan.expectedChange?.written, protection: facts.protection,
                        selection: selection, styling: plan.styling, anchored: preview != nil,
                        undo: preview.map { .preview($0, inferred: $0.caret) })
        let reported = prior.mark?.version.edit == id && !facts.shiftedMark ? facts.reportedLength : nil
        mark.recordContinuation(plan, length: facts.documentLength, reported: reported)
        mark.held = plan.held
        // Protection that ended since proves nothing about the same edit.
        if mark.range == nil, let old = prior.mark, old.version.edit == id { mark.unplaced = old.unplaced }
        if facts.privacy == .protected { mark.allowUnplaced() }
        return mark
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

    private func afterPrefix(_ plan: WritePlan, _ continuation: WriteOutcome.PrefixContinuation,
                             _ frame: InputContext) -> Step {
        facts.typingTarget = nil
        if let suffix = plan.suffix,
           TitiqSplitUsesImmediate(suffix.destination.path),
           case .immediate = continuation, case .remainder(nil) = phase {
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
        guard case .verify(let origin) = continuation, case .remainder(let pending?) = phase else {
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

    func resumeRemainder(_ frame: InputContext, _ reported: ObservedRange) -> Step {
        if case .remainder(nil) = phase, !EditProof.noMark(reported) { return waitForMarkEnd(frame) }
        if case .value(let mark) = reported, mark.length > 0 {
            guard case .remainder(let rest?) = phase, facts.privacy == .normal,
                  facts.selection == nil || facts.selection == rest.caret,
                  [.space, .return, .delete, .tab, .directCommand, .other].contains(frame.key)
            else { return waitForMarkEnd(frame) }
        }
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
        let source = writeSource(preview: preview)
        var length = source.documentLength
        if suffix != nil, case .commit(let text) = action, let origin = source.origin,
           WritePlan.needsLength(text, at: origin, replacing: old?.text)
            || (suffix?.destination.path == .located && (facts.documentLength ?? -1) >= origin.end) {
            length = facts.documentLength
        }
        // After protection changed, the write still records where it went,
        // but text and carets seen before the change neither verify it nor
        // move its caret, and it makes no Undo target (#257).
        let stale = facts.invalidated
        let anchor = stale ? source.staleAnchor(documentLength: length)
            : source.anchor(documentLength: length, commitCursorOffset: facts.reply?.result?.cursorOffset ?? 0,
                            knownLength: old?.knownLength)
        var plan = WritePlan(token: frame.token, ordinal: WriteOrdinal(number()),
                             protection: facts.protection, target: source.target, action: action,
                             anchor: anchor)
        plan.split = suffix.map(WritePlan.Split.prefix)
        plan.plannedAgain = again
        plan.held = held
        if let fresh = facts.typingTarget { plan.recovery = .typing(fresh) }
        plan.settles = action.endsEdit && facts.privacy == .normal
        if case .commit = action, facts.reply?.privateInput != true, plan.settles {
            plan.undoID = facts.reply?.result?.undoID
        }
        describe(&plan, frame, isPreview: preview != nil, splitOrigin: splitOrigin)
        return propose(plan, frame, then: next)
    }

    // The place of the next write, the first that applies: the rest of a
    // split, a new place to type, the commit an Undo previews, a reconverted
    // selection, the mark, or the selection last read, if it is known.
    private func writeSource(preview: Committed?) -> WriteSource {
        if case .remainder(let rest?) = phase {
            return WriteSource(target: .selection(rest.caret), origin: rest.caret, priorSelection: rest.caret,
                               prefix: rest.prefix, documentLength: rest.documentLength)
        }
        if let fresh = facts.typingTarget {
            return WriteSource(target: .selection(fresh.range), origin: fresh.range,
                               priorText: fresh.text, priorSelection: fresh.range)
        }
        if let preview {
            return WriteSource(target: .selection(preview.span), origin: preview.span,
                               priorText: preview.text, priorSelection: preview.caret)
        }
        if let selected = facts.selected {
            let chosen = selected.text
            return WriteSource(target: .selection(chosen.range), origin: chosen.range,
                               priorText: chosen.text, priorSelection: chosen.range)
        }
        if let mark = phase.mark {
            return WriteSource(target: mark.range.map(WriteTarget.mark) ?? .implicitMark(length: mark.text.utf16.count),
                               origin: mark.range, priorText: mark.text, priorSelection: mark.previousCaret)
        }
        return WriteSource(target: .noMark, origin: facts.selection, priorSelection: facts.selection)
    }

    // How the write looks, and which evidence its destination needs.
    private func describe(_ plan: inout WritePlan, _ frame: InputContext, isPreview: Bool,
                          splitOrigin: TitiqSplitOrigin) {
        if case .cursor = frame.trigger {
            plan.styling = phase.mark?.styling ?? .plain
            return
        }
        if case .remainder(let pending?) = phase {
            plan.styling = pending.styling
            plan.splitOrigin = splitOrigin
            return
        }
        let styling = MarkStyle(facts.reply)
        plan.styling = plan.held > 0 ? MarkStyle(styling, shiftedBy: plan.held) : styling
        if isPreview {
            plan.verification = .undoPreview
        } else if facts.selected == nil {
            switch phase {
            case .idle: plan.verification = .initial
            case .editing(let prior) where !prior.anchored:
                plan.verification = .continuing
                plan.continuation = prior.continuation
            case .editing, .away, .recovering, .remainder: break
            }
        }
    }

    // Protection overtook the write before it began. An ordinary write to a
    // mark whose place was never fixed, or with no mark, is planned once more under the new
    // protection, without the old evidence or an Undo (#257). Nothing is
    // sent again, and a write planned again is not planned a third time.
    // Parts of a split, an anchored mark, a recovery and Undo stop as before.
    private func planAgain(_ plan: WritePlan, _ frame: InputContext, then next: FollowUp) -> Step? {
        guard facts.followingFrom == nil, !plan.plannedAgain, plan.split == nil, !plan.splitMark, plan.recovery == nil,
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

    func written(_ write: PlannedWrite, _ outcome: WriteOutcome, original: Committed?,
                 receipt: AppliedCommit? = nil) -> Step {
        let (plan, frame, next) = (write.plan, write.context, write.next)
        if outcome == .protectionChanged, let step = planAgain(plan, frame, then: next) { return step }
        if let step = recoveryWritten(plan, outcome, frame, receipt: receipt) { return step }
        if case .cursor = frame.trigger { return finish(frame) }
        if plan.undoRollback != nil { return rollbackWritten(frame, then: next, receipt: receipt) }
        if plan.verification == .undoPreview { return undoWritten(outcome, frame, original: original) }
        if let step = splitWritten(plan, outcome, frame, then: next) { return step }
        guard outcome.canSettle else { return failedWrite(plan, outcome, frame) }
        facts.retryTap = false
        facts.selected = nil
        let change = plan.expectedChange
        guard settle(write, outcome, change, receipt) else { return discardSession(frame) }
        if outcome == .confirmed, write.revision == revision, !plan.plannedAgain {
            frame.following?.wrote(plan, change, in: phase)
            facts.nextModeKey = write.deferredModeKey
        }
        facts.selection = change?.selection
        facts.documentLength = documentLength(after: plan, change, then: next)
        return advance(frame, next)
    }

    // A written commit, or an empty mark, ends its edit and leaves the caret
    // somewhere: nowhere known if anything advanced the context meanwhile.
    private func settle(_ write: PlannedWrite, _ outcome: WriteOutcome, _ change: ExpectedChange?,
                        _ receipt: AppliedCommit?) -> Bool {
        let resting = !facts.shiftedMark && write.revision == revision ? resting(write.plan, outcome, change) : .unknown
        switch write.plan.action {
        case .commit:
            guard let receipt else { return false }
            commitApplied(receipt, leaving: resting)
        case .mark(let text, _):
            if text.isEmpty { markEmptied(at: resting.caret) }
        }
        return true
    }

    // A written prefix goes on to its rest; a rest that was not written
    // waits or is dropped. Nil for any other write or result.
    private func splitWritten(_ plan: WritePlan, _ outcome: WriteOutcome, _ frame: InputContext,
                              then next: FollowUp) -> Step? {
        if outcome == .unproven, let step = holdSplit(plan, frame) { return step }
        if plan.splitPrefix, let continuation = outcome.prefixContinuation {
            return afterPrefix(plan, continuation, frame)
        }
        guard plan.splitMark, !outcome.attempted else { return nil }
        if outcome == .occupied { return waitForMarkEnd(frame) }
        guard case .route = next else { return deferRemainder(frame) }
        return outcome == .unproven ? holdRemainder(frame) : discardRemainder(frame)
    }

    // The resting caret and the commit available for Undo.
    private func resting(_ plan: WritePlan, _ outcome: WriteOutcome, _ change: ExpectedChange?) -> Resting {
        guard let change, plan.settles, outcome != .unlocatedPrefix else { return .unknown }
        let end = outcome == .insertedAtEnd ? change.written.end : change.selection.location
        guard let caret = DocumentRange(location: end, length: 0) else { return .unknown }
        guard case .commit(let text) = plan.action else { return .caret(caret) }
        guard let id = plan.undoID else {
            let held = min(plan.held, change.written.length)
            return .caret(caret, start: change.written.location + held)
        }
        // The session undoes only its last commit: with a held prefix,
        // the text after it at the end of what was written (#211).
        let last = String(decoding: text.utf16.dropFirst(plan.held), as: UTF16.self)
        guard !last.isEmpty,
              let span = DocumentRange(location: change.written.end - last.utf16.count, length: last.utf16.count),
              span.location >= change.written.location else { return .caret(caret) }
        return .committed(Committed(id: id, text: last, span: span, caret: caret,
                                    cursorOffset: facts.reply?.result?.cursorOffset ?? 0))
    }

    // The length the next write may compare with: the one this write
    // expected, or, if it expected none and is a rest followed by a key, the
    // known one it added to.
    private func documentLength(after plan: WritePlan, _ change: ExpectedChange?, then next: FollowUp) -> Int? {
        guard case .route = next, plan.anchor?.prefix != nil, let length = facts.documentLength,
              let change, change.documentLength == nil else { return change?.documentLength }
        let (updated, overflow) = length.addingReportingOverflow(change.written.length)
        return overflow ? nil : updated
    }
}

// Where one write goes and what was last known there. It lasts only while
// its plan is made: the Core never keeps it (#360).
private struct WriteSource {
    let target: WriteTarget
    let origin: DocumentRange?
    let priorText: String?
    let priorSelection: DocumentRange?
    let prefix: SelectedText?
    let documentLength: Int?

    init(target: WriteTarget, origin: DocumentRange?, priorText: String? = nil,
         priorSelection: DocumentRange?, prefix: SelectedText? = nil, documentLength: Int? = nil) {
        self.target = target
        self.origin = origin
        self.priorText = priorText
        self.priorSelection = priorSelection
        self.prefix = prefix
        self.documentLength = documentLength
    }

    func anchor(documentLength: Int?, commitCursorOffset: Int32, knownLength: Int?) -> WriteAnchor? {
        origin.map {
            WriteAnchor(original: $0, documentLength: documentLength, commitCursorOffset: commitCursorOffset,
                        priorText: priorText, priorSelection: priorSelection, knownLength: knownLength,
                        prefix: prefix)
        }
    }

    // The place, without the text and carets seen there or the cursor of the
    // reply. A rest keeps its prefix and length: they prove its place.
    func staleAnchor(documentLength: Int?) -> WriteAnchor? {
        origin.map {
            WriteAnchor(original: $0, documentLength: documentLength, commitCursorOffset: 0, prefix: prefix)
        }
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
