// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqSplitMark

extension Core {
    var hasRemainder: Bool {
        if case .remainder = phase { return true }
        return false
    }

    func releasePresentation() {
        stageCandidates(nil)
        clearReservation()
        if let original = returnMode { mode = original }
        returnMode = nil
    }

    func resume(_ frame: InputContext) -> Step {
        if frame.key != nil {
            // A reset during this key is different from a fresh key
            // arriving after a previous operation was interrupted.
            if case .recovering = phase { return observe(frame, then: .resume) }
            return observe(frame)
        }
        guard case .away = phase else { return finish(frame) }
        return observe(frame)
    }

    func observeAccess(_ protection: Protection) {
        if case .unobserved = facts.access {
            facts.access = .valid(TitiqSplitAccessForField(
                protection == .protected, capabilities.contains(.selectedRange),
                capabilities.contains(.surroundingText)))
            adopt(protection)
        } else if facts.protection != protection {
            invalidateAccess(protection)
        }
    }

    func invalidateAccess(_ protection: Protection) {
        facts.access = .invalidated
        adopt(protection)
        facts.selection = nil
        facts.documentLength = nil
        expireUndo()
    }

    private enum Report { case mark(ObservedRange), step(Step) }

    // The reported mark, or the step taken instead when protection changed.
    private func report(_ observation: Observation, _ frame: InputContext, then next: FollowUp) -> Report {
        switch observation {
        case .normal(let mark, let selection):
            observeAccess(.normal)
            if case .value(let range) = selection { facts.selection = range }
            return .mark(mark)
        case .protected(let mark):
            observeAccess(.protected)
            expireUndo()
            return .mark(mark)
        case .changed:
            // Only protection may have changed: look once more under it,
            // unless the operation already adapted to a change (#257).
            let first = !facts.invalidated
            invalidateAccess(.protected)
            if first { return .step(observe(frame, then: next)) }
            guard frame.key != nil, !hasRemainder, !facts.restoring else { return .step(finish(frame)) }
            return .mark(.unavailable)
        }
    }

    func observed(_ observation: Observation, _ frame: InputContext, then next: FollowUp) -> Step {
        if let prior = facts.followingFrom, !prior.accepts(observation, in: self) { return stopFollowing(frame) }
        // A click interrupted the last reset. Compare before replacing the
        // original observation, without reading any document text.
        if case .delegateRemainder = next {
            if case .normal(let mark, .value(let selection)) = observation,
               EditProof.noMark(mark), selection == facts.selection {
                frame.disposition = .passThrough
            }
            return finish(frame)
        }
        facts.selection = nil
        switch report(observation, frame, then: next) {
        case .mark(let mark):
            if let refused = phase.refusedMark { return observeRefusal(refused, mark, frame) }
            return observedMark(mark, frame, then: next)
        case .step(let step): return step
        }
    }

    private func observedMark(_ reported: ObservedRange, _ frame: InputContext, then next: FollowUp) -> Step {
        // The application moved the caret from where Titiq left it: what
        // comes next no longer follows our last commit (#415). Seen at any
        // key, as the next mark would give the caret a new place.
        if case .idle(let resting) = phase, let selection = facts.selection, resting.moved(to: selection) {
            advanceContext(within: frame)
        }
        facts.leftover = phase.mark == nil
            ? ReportedSpan.leftover(reported, documentLength: facts.documentLength) : nil

        // No text is queued. The converter still owns the first reading.
        // Bind the next request and its write to the same empty caret.
        if let caret = facts.initialCaret { return continueInitial(caret, reported, frame, next) }
        if case .retryCharacter = next { return send(.key, frame) }
        if case .observeFreshKey = next {
            return EditProof.noMark(reported) ? route(frame) : delegate(frame)
        }
        if hasRemainder { return resumeRemainder(frame, reported) }

        facts.report = reported
        if let mark = doubted(by: frame) { return interruptContinuation(mark, frame) }
        if let step = routeSight(reported, frame) ?? leaveUnread(reported, frame) { return step }
        guard let mark = phase.mark else { return routeAfterObservation(reported, frame) }
        if case .recovering = phase {
            guard active, facts.splitPath != .blocked,
                  mark.canResume(reported, selection: facts.selection) || isLast(mark, frame)
            else { return mayHaveEnded(mark) ? unsettledUnread(mark, frame) : finish(frame) }
            return finishInterruptedMark(mark, frame, report: reported, then: next)
        }
        return continueMark(mark, reported, frame)
    }

    private func continueInitial(_ caret: DocumentRange, _ reported: ObservedRange,
                                 _ frame: InputContext, _ next: FollowUp) -> Step {
        let matches = continues(frame) && facts.privacy == .normal && !facts.invalidated
            && EditProof.noMark(reported) && facts.selection == caret
        // The reset following an unused key could have moved the caret.
        if case .delegateInitial = next { return matches ? delegate(frame) : finish(frame) }
        guard matches else { return endUnwritten(frame) }
        facts.typingTarget = TypingTarget(range: caret, text: "", report: reported)
        return send(.key, frame)
    }

    // The report for a mark that is not in recovery: its edit ends, goes on
    // as it is, or is first checked where it was proven. One that cannot be
    // checked there (protected, or of an unknown range) goes to recovery.
    private func continueMark(_ mark: Mark, _ reported: ObservedRange, _ frame: InputContext) -> Step {
        if endMark(reported, for: mark) {
            return discardSession(frame, then: frame.key == nil ? .finish : .route)
        }
        if facts.privacy == .protected, mark.anchored, mark.range != nil {
            recover(mark)
            // Unread, every key ends the mark in its own turn (routeUnread).
            return discardSession(frame, then: frame.isTyping || settingsUnread ? .resume : .finish)
        }
        // A delayed report may still refer to the same edit (#264).
        if case .editing = phase, !mark.anchored {
            if case .cursor = frame.trigger {
                guard facts.privacy == .normal, let range = mark.range else { return finish(frame) }
                return check(mark.proof(range, facts.protection), .redraw, frame)
            }
            if let caret = facts.selection { changeMark { $0.drift = $0.drift(reported, caret) } }
            guard acceptsContinuation(mark, reported) else { return interruptContinuation(mark, frame) }
            return route(frame)
        }
        guard let range = mark.range else {
            recover(mark)
            let ends = endsUnplaced(mark, frame) || (mark.place.isUnreliable && frame.settlesMark)
            if mark.unplaced == .once, ends { return discardSession(frame, then: .resume) }
            if frame.key != nil { frame.disposition = .passThrough }
            return discardSession(frame)
        }
        return check(mark.proof(range, facts.protection), .continuing, frame)
    }

    func checked(_ status: MarkStatus, _ purpose: CheckPurpose, _ frame: InputContext) -> Step {
        let succeeded = status == .current
        switch purpose {
        case .redraw:
            guard succeeded, let mark = phase.mark else { return finish(frame) }
            return write(.mark(mark.text, selection: mark.selection), frame, then: .finish, held: mark.held)
        case .continuing: return continuingChecked(status, frame)
        case .beforeUndo:
            guard succeeded, let target = phase.undoTarget else { return finish(frame) }
            return send(.prepareUndo(target.id), frame)
        case .afterPreview:
            guard succeeded, let original = phase.undoTarget, let preview = facts.reply?.preedit,
                  let cursor = preview.cursor,
                  let position = MarkedRange(cursor: cursor, in: preview.text) else { return finish(frame) }
            return write(.mark(preview.text, selection: position), frame, then: .finish, preview: original)
        case .afterSelection:
            guard succeeded, continues(frame) else { return leaveSelection(frame, moved: status == .changed) }
            if let reply = facts.reply { return apply(reply, frame) }
            // A key that overtook the answer, not sent yet.
            return mode == .direct ? leaveSelection(frame, moved: false) : send(.key, frame)
        }
    }

    // A key overtook the conversion of a selection before its answer was
    // written: the session goes on only where that selection still is (#400).
    func continueSelection(_ selected: Conversion, _ frame: InputContext) -> Step {
        facts.selected = Conversion(text: selected.text, protection: selected.protection, carried: true)
        facts.fallOutOfStep()
        return observe(frame)
    }

    // Under protection too: the user chose this text, and no other is read.
    func compare(_ selected: Conversion, _ frame: InputContext) -> Step {
        check(.selection(selected.text, selected.protection), .afterSelection, frame)
    }

    // The reading is dropped. A key that went on from it is typed anew only
    // where the selection is known to have moved: over one that may still be
    // there it would replace the text the user chose to convert.
    private func leaveSelection(_ frame: InputContext, moved: Bool) -> Step {
        let again = moved && facts.selected?.carried == true
        facts.selected = nil
        facts.reply = nil
        return discardSession(frame, then: again ? .resume : .finish)
    }

    // A mark that is still where it was proven goes on with this key; any
    // other is kept for recovery. One an undo restored at an inferred caret
    // may, in an ordinary field, only be unreadable for now: it is left as
    // it is.
    private func continuingChecked(_ status: MarkStatus, _ frame: InputContext) -> Step {
        guard var mark = phase.mark else { return finish(frame) }
        if status == .unavailable, mark.previousCaret != nil, facts.privacy == .normal, !isLast(mark, frame) {
            if frame.settlesMark { keyStopped() }
            return finish(frame)
        }
        mark.anchored = true
        guard status == .current else {
            recover(mark)
            return discardSession(frame, then: frame.key == nil ? .finish : .resume)
        }
        mark.stopped = false
        mark.absence = nil
        mark.provenStart = facts.provenStart
        reconciled(mark)
        return route(frame)
    }

    // Invalidate server history without losing our obligation to reconcile
    // the application's still visible mark on a future call.
    func discardSession(_ frame: InputContext, then next: FollowUp = .finish) -> Step {
        advanceContext(within: frame)
        releasePresentation()
        if settingsUnread { return goOnUnsent(frame, then: next) }
        return send(.resetContext, frame, then: next)
    }

    func reedit(_ frame: InputContext) -> Step {
        facts.retryTap = facts.doubleTap && frame.key == .kana && phase.mark == nil
        facts.doubleTap = false
        if phase.mark != nil { return send(.toggleKana, frame) }
        return awaitHost(frame) { (.selection, .readSelection(frame.token, facts.privacy)) }
    }

    func selected(_ value: Observed<SelectedText>, _ frame: InputContext) -> Step {
        if facts.registering {
            facts.registering = false
            let text: String?
            if case .value(let selected) = value, facts.privacy == .normal {
                text = selected.text
            } else {
                text = nil
            }
            return external(.registerWord(selection: text), frame, then: .callback)
        }
        switch value {
        case .value(let selected):
            guard continues(frame) else { return finish(frame) }
            facts.selected = Conversion(text: selected, protection: facts.protection, carried: false)
            return send(.reconvert(selected), frame)
        case .absent: return undo(frame)
        case .forbidden, .unavailable: return finish(frame)
        }
    }
}

extension Core {
    // interruptRecovery. Keep only this field's mark. The replacement
    // session has already dropped the old history, so do not send Submit.
    func interruptRecovery(_ frame: InputContext) -> Step {
        guard var mark = phase.mark else { return finish(frame) }
        // A sample taken before a protection change cannot attest to the
        // spelling still inside that mark.
        mark.anchored = true
        recover(mark)
        return hideRecoveredCandidates(frame, then: .finish)
    }

    // A key overtook an answer before its write, as when the application
    // handles it inside a question of ours. The text shown ends first, and
    // the key is then typed anew (#258).
    func endUnwritten(_ frame: InputContext) -> Step {
        if var mark = phase.mark {
            mark.anchored = true
            mark.allowUnplaced()
            recover(mark)
        }
        return discardSession(frame, then: .resume)
    }

    func restoreFailed(_ frame: InputContext) -> Step {
        guard !facts.restoring, facts.typingTarget == nil, let mark = phase.mark else { return finish(frame) }
        if facts.splitPath == .blocked { return interruptRecovery(frame) }
        facts.restoring = true
        recover(mark)
        return finishInterruptedMark(mark, frame, report: facts.report ?? .unavailable)
    }

    func finishInterruptedMark(_ mark: Mark, _ frame: InputContext, report: ObservedRange = .unavailable,
                               then next: FollowUp = .finish) -> Step {
        let query = RecoveryQuery(mark: mark, protection: facts.protection, selection: facts.selection,
                                  interrupted: !facts.restoring,
                                  typing: !settingsUnread && !facts.restoring && mode != .direct && frame.isTyping,
                                  replacing: endsUnplaced(mark, frame), last: isLast(mark, frame),
                                  initialReport: report, namedOnly: mayHaveEnded(mark))
        return awaitHost(frame, then: next) { (.recovery, .recover(frame.token, query)) }
    }

    func recovered(_ result: RecoveryResult, _ frame: InputContext, then next: FollowUp) -> Step {
        guard case .recovering(let old) = phase else { return finish(frame) }
        switch result {
        case .interrupted: return mayHaveEnded(old) ? unsettledUnread(old, frame) : interruptRecovery(frame)
        case .unresolved: return unsettled(old, frame, then: next)
        case .released: return release(old, frame)
        case .ended(let report):
            guard endMark(report, for: old) else { return finish(frame) }
            return finishedLocalMark(frame, .gone)
        case .typing(let target):
            return typeOutside(old, at: target, frame)
        case .endProtected(let span):
            guard let end = DocumentRange(location: span.end, length: 0) else { return finish(frame) }
            return finishClientMark("", at: .selection(end), proof: .endProtected(span), frame)
        case .commit(let text, let replacement, let held, let observed):
            let target = replacement.map(WriteTarget.selection) ?? .implicitMark(length: old.text.utf16.count)
            let proof = RecoveryWrite.finish(observed, held: held, refused: old.refusal != nil)
            return finishClientMark(text, at: target, proof: proof, frame)
        }
    }

    func finishClientMark(_ text: String, at target: WriteTarget, proof: RecoveryWrite,
                          _ frame: InputContext) -> Step {
        var plan = WritePlan(token: frame.token, ordinal: WriteOrdinal(number()), protection: facts.protection,
                             target: target, action: .commit(text))
        plan.recovery = proof
        return propose(plan, frame, then: .finish)
    }

    func recoveryWritten(_ plan: WritePlan, _ outcome: WriteOutcome, _ frame: InputContext,
                         receipt: AppliedCommit?) -> Step? {
        guard let proof = plan.recovery else { return nil }
        switch proof {
        case .preserve, .insert: return splitRecoveryWritten(proof, frame, receipt)
        default: break
        }
        if case .typing = proof {
            facts.typingTarget = nil
            // The ordinary response owns this new edit. On a stale target
            // keep the old recovery record and forget the server's reply.
            if !outcome.attempted { return discardSession(frame) }
            facts.initialCaret = nil
            return nil
        }
        guard let receipt else {
            return unfinished(proof, outcome, frame)
        }
        commitApplied(receipt)
        return finishedLocalMark(frame, .written(plan.finishedRange))
    }

    private func unfinished(_ proof: RecoveryWrite, _ outcome: WriteOutcome, _ frame: InputContext) -> Step {
        if let step = leaveAttempted(outcome, frame) { return step }
        if outcome == .targetChanged || facts.restoring {
            // Under protection no key is held (#401).
            let passes = facts.restoring && outcome == .notAttempted && frame.key != nil
                && facts.privacy == .protected
            return passes ? delegate(frame) : interruptRecovery(frame)
        }
        // Nor may the key replace the mark when the field or only its
        // protection changed after the mark was checked (#258). A field
        // that takes no named place refuses each time: no key is held.
        if outcome == .protectionChanged { return interruptRecovery(frame) }
        if outcome == .notAttempted, capabilities.contains(.explicitReplacement) { return interruptRecovery(frame) }
        if [.unconfirmed, .notAttempted].contains(outcome), case .finish = proof { return interruptRecovery(frame) }
        return frame.key == nil ? finish(frame) : delegate(frame)
    }

    private func finishedLocalMark(_ frame: InputContext, _ end: MarkEnd) -> Step {
        guard case .idle = phase else { return finish(frame) }
        clearReservation()
        advanceContext(within: frame)
        if case .written(let word?) = end { markFinished(at: word) }
        facts.selection = nil
        facts.documentLength = nil
        return hideRecoveredCandidates(frame, then: afterFinishedMark(frame, end))
    }
}

extension InputContext {
    var isTyping: Bool { key == .character || key == .shiftCharacter }
    var isReplacing: Bool { markRisk.replaces(protected: true) }
}
