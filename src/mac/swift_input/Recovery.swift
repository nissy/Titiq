// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

extension Core {
    var hasRemainder: Bool {
        if case .remainder = phase { return true }
        return false
    }

    func clearEdit() {
        phase = .idle
        candidate = nil
        reservation = nil
        if let original = returnMode { mode = original }
        returnMode = nil
    }

    func reset(_ op: Operation, then next: FollowUp) -> Step {
        clearEdit()
        committed = nil
        revision &+= 1
        return send(.resetContext, op, then: next)
    }

    func resume(_ op: Operation) -> Step {
        guard case .away = phase else { return finish(op) }
        return observe(op)
    }

    func observed(_ observation: Observation, _ op: Operation) -> Step {
        let reported: ObservedRange
        switch observation {
        case .normal(let mark, let selection):
            reported = mark
            if case .value(let range) = selection { op.selection = range }
        case .protected(let mark):
            reported = mark
            op.protection = .protected
            committed = nil
        }

        if case .remainder(let rest) = phase {
            if op.protection == .normal && op.selection == rest.caret {
                return check(.commit(range: rest.prefix.range, text: rest.prefix.text,
                                     selection: rest.caret), .beforeRemainder, op)
            }
            return discardRemainder(op)
        }

        guard let mark = phase.mark else { return route(op) }
        if EditProof.noMark(reported) {
            // A late result must never apply at the new selection.
            return reset(op, then: op.key == nil ? .finish : .route)
        }
        if op.protection == .protected {
            if case .recovering = phase { return delegate(op) }
            guard case .editing = phase, !mark.anchored else {
                phase = .recovering(mark)
                return discardSession(op)
            }
        }
        if case .recovering = phase { return finishInterrupted(mark, op) }
        // An uninterrupted edit is owned by the application until it reports
        // a zero length. The reported text and length can lag several keys.
        if case .editing = phase, !mark.anchored {
            if case .cursor = op.trigger {
                guard op.protection == .normal, let range = mark.range else { return finish(op) }
                return check(mark.proof(range, op.protection), .redraw, op)
            }
            return route(op)
        }
        guard let range = mark.range else {
            phase = .recovering(mark)
            if op.key != nil { op.disposition = .passThrough }
            return discardSession(op)
        }
        return check(mark.proof(range, op.protection), .continuing, op)
    }

    func checked(_ ok: Bool, _ purpose: CheckPurpose, _ op: Operation) -> Step {
        switch purpose {
        case .redraw:
            guard ok, let mark = phase.mark else { return finish(op) }
            return write(.mark(mark.text, selection: mark.selection), op, then: .finish)
        case .continuing:
            guard var mark = phase.mark else { return finish(op) }
            guard ok else {
                if case .activate = op.trigger { return finish(op) }
                phase = .recovering(mark)
                return discardSession(op)
            }
            mark.anchored = true
            phase = .editing(mark)
            return route(op)
        case .interrupted:
            guard ok, let mark = phase.mark else {
                if op.restoring { return finish(op) }
                return delegate(op)
            }
            return write(.commit(mark.text), op, then: op.restoring ? afterFailure(op) : .resetAndRoute)
        case .beforeUndo:
            guard ok, let target = op.preview else { return finish(op) }
            return send(.prepareUndo(target.id), op)
        case .afterPreview:
            guard ok, let preview = op.reply?.preedit, let cursor = preview.cursor,
                  let position = MarkedRange(cursor: cursor, in: preview.text) else { return finish(op) }
            return write(.mark(preview.text, selection: position), op, then: .undo)
        case .afterSelection:
            guard ok, let reply = op.reply else { return reset(op, then: .finish) }
            return apply(reply, op)
        case .beforeRemainder:
            guard ok, case .remainder(let rest) = phase else { return discardRemainder(op) }
            return write(.mark(rest.text, selection: rest.selection), op, then: .route)
        }
    }

    // Invalidate server history without losing our obligation to reconcile
    // the application's still visible mark on a future call.
    func discardSession(_ op: Operation) -> Step {
        committed = nil
        reservation = nil
        candidate = nil
        revision &+= 1
        return send(.resetContext, op)
    }

    func discardRemainder(_ op: Operation) -> Step {
        switch op.key {
        case .arrow:
            op.disposition = .passThrough
            return finish(op)
        case .escape: return reset(op, then: .finish)
        case .character, .shiftCharacter, .eisu, .kana: return reset(op, then: .route)
        case nil, .space, .return, .delete, .other, .directCommand, .backslash, .tab, .unmapped:
            op.disposition = .passThrough
            return reset(op, then: .finish)
        }
    }

    func restoreFailed(_ op: Operation) -> Step {
        guard !op.restoring, let mark = phase.mark else { return finish(op) }
        op.restoring = true
        phase = .recovering(mark)
        return finishInterrupted(mark, op)
    }

    private func afterFailure(_ op: Operation) -> FollowUp {
        if op.key == .character || op.key == .shiftCharacter { return .retryCharacter }
        if let mode = op.modeTarget { return .changeMode(mode) }
        return .finish
    }

    private func finishInterrupted(_ mark: Mark, _ op: Operation) -> Step {
        guard let range = mark.range else { return delegate(op) }
        return check(mark.proof(range, op.protection), .interrupted, op)
    }

    func reedit(_ op: Operation) -> Step {
        op.retryTap = op.doubleTap && op.key == .kana && phase.mark == nil
        op.doubleTap = false
        if phase.mark != nil { return send(.toggleKana, op) }
        op.waiting = .selection
        return .perform(.readSelection(op.token, op.protection))
    }

    func selected(_ value: Observed<SelectedText>, _ op: Operation) -> Step {
        if let tool = op.registration {
            op.registration = nil
            let text: String?
            if case .value(let selected) = value, op.protection == .normal { text = selected.text }
            else { text = nil }
            return external(.launch(tool, selection: text), op, then: .callback)
        }
        switch value {
        case .value(let selected):
            op.selected = selected
            return send(.reconvert(selected), op)
        case .absent: return undo(op)
        case .forbidden, .unavailable: return finish(op)
        }
    }

    func undo(_ op: Operation) -> Step {
        guard phase.mark == nil, op.protection == .normal, let target = committed,
              op.selection == target.caret else { return finish(op) }
        op.preview = target
        return check(.commit(range: target.span, text: target.text, selection: target.caret),
                     .beforeUndo, op)
    }

    func preview(_ reply: Reply, _ op: Operation) -> Step {
        guard let target = op.preview, target.matches(reply) else { return finish(op) }
        op.reply = reply
        return check(.commit(range: target.span, text: target.text, selection: target.caret),
                     .afterPreview, op)
    }

    func rollback(_ op: Operation) -> Step {
        guard let original = op.preview, let mark = phase.mark else { return finish(op) }
        op.preview = nil
        phase = .recovering(mark)
        return write(.commit(original.text), op, then: .rollback)
    }
}
