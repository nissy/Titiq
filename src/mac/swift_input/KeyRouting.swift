// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

extension Core {
    func observe(_ op: Operation) -> Step {
        op.waiting = .observation
        return .perform(.observe(op.token))
    }

    func check(_ proof: Proof, _ purpose: CheckPurpose, _ op: Operation) -> Step {
        op.waiting = .checking(purpose)
        return .perform(.check(op.token, proof))
    }

    func send(_ kind: Request.Kind, _ op: Operation, then next: FollowUp = .finish) -> Step {
        let options = InputSettings(mode: mode, liveConversion: settings.liveConversion,
                                    correctionContext: settings.correctionContext,
                                    yenAsBackslash: settings.yenAsBackslash)
        let context = RequestContext(settings: options, capabilities: capabilities,
            text: op.protection == .protected ? .protected : .normal(preceding: nil, correctionPreceding: nil),
            privateInput: nil)
        var request = Request(token: op.token, id: RequestID(number()), kind: kind,
                              revision: revision, context: context)
        request.refreshSettings = configurationRetry && op.refreshedSettings == nil
        if case .key = kind, phase.mark == nil, op.protection == .normal,
           capabilities.contains([.selectedRange, .surroundingText]) {
            request.precedingLength = op.correctionLength
        }
        if case .reconvert = kind { request.reconversionCallback = op.reconversionCallback }
        op.next = next
        op.waiting = .sending(request)
        return .perform(.send(request))
    }

    func route(_ op: Operation) -> Step {
        switch op.trigger {
        case .activate, .click: return redisplay(op)
        case .cursor: return finish(op)
        case .registerWord: return registerWord(op)
        case .toolResult(let reply):
            guard let result = reply.result else { return finish(op) }
            op.reply = reply
            return write(.commit(result.text), op, then: .finish)
        case .deactivate: return finish(op)
        case .submit: return phase.mark == nil ? finish(op) : send(.submit, op)
        case .mode(let target): return switchMode(target, op)
        case .reedit: return reedit(op)
        case .candidate(let action): return send(.candidate(action), op)
        case .callback(let correction):
            return dispatch(correction, op)
        case .key(let key):
            switch key {
            case .unmapped: return delegate(op)
            case .kana: return switchMode(.hiragana, op)
            case .eisu:
                if op.doubleTap { return send(.commitRaw, op) }
                return switchMode(phase.mark == nil ? .direct : .halfASCII, op)
            case .backslash:
                if mode == .direct && settings.yenAsBackslash {
                    return write(.commit("\\"), op, then: .finish)
                }
            case .space, .return, .character, .escape, .delete, .shiftCharacter,
                 .arrow, .tab, .directCommand, .other: break
            }
            if mode == .direct && key != .directCommand { return delegate(op) }
            if phase.mark == nil && settings.correctionContext && op.protection == .normal
                && capabilities.contains([.selectedRange, .surroundingText]) {
                return send(.testKey, op)
            }
            return send(.key, op)
        }
    }

    func delegate(_ op: Operation) -> Step {
        revision &+= 1
        committed = nil
        op.disposition = .passThrough
        return finish(op)
    }

    func received(_ reply: Reply, _ kind: Request.Kind, _ op: Operation) -> Step {
        let succeeded = reply.sent && (reply.error == nil || reply.error == .success)
        switch kind {
        case .resetContext:
            if !succeeded { return finish(op) }
            return advance(op)
        case .testKey:
            // Only used without a composition. A missing context hint does
            // not determine whether the actual key was handled.
            if succeeded { op.correctionLength = reply.live.precedingTextRequestLength ?? 0 }
            return send(.key, op)
        case .prepareUndo: return preview(reply, op)
        case .undo:
            guard let undo = op.preview, undo.matches(reply) else { return rollback(op) }
            committed = nil
            op.reply = reply
            return present(op)
        case .turnOn(let target):
            if reply.error == .restoreFailed { return restoreFailed(op) }
            return send(.mode(target), op)
        case .mode(let target):
            if reply.error == .restoreFailed && phase.mark != nil { return restoreFailed(op) }
            mode = target
            return showMode(op)
        case .getStatus:
            if succeeded, let confirmed = reply.currentMode { mode = confirmed }
            return finish(op)
        case .turnOff, .submit:
            if case .turnOff = kind { mode = .direct }
            let fallback = !succeeded || (op.modeTarget == nil && reply.result == nil)
            if fallback, let mark = phase.mark {
                return write(.commit(mark.text), op, then: .reset)
            }
            guard succeeded, let result = reply.result else {
                if phase.mark != nil, let start = MarkedRange(cursor: 0, in: "") {
                    return write(.mark("", selection: start), op, then: .present)
                }
                return present(op)
            }
            op.reply = reply
            return write(.commit(result.text), op, then: .present)
        case .key, .toggleKana, .commitRaw, .correct, .callback, .candidate, .reconvert: break
        }

        if reply.error == .restoreFailed {
            if case .correct = kind {
                // Never finish the user's mark from a timer.
                if let mark = phase.mark { phase = .recovering(mark) }
                return finish(op)
            }
            return restoreFailed(op)
        }
        guard succeeded, reply.consumed == true else {
            if case .key = kind { return delegate(op) }
            if case .commitRaw = kind { return switchMode(phase.mark == nil ? .direct : .halfASCII, op) }
            return finish(op)
        }
        op.reply = reply
        if let selected = op.selected {
            return check(.selection(selected, op.protection), .afterSelection, op)
        }
        if let url = reply.url, reply.deletion == nil {
            return external(.open(url), op, then: .applyReply)
        }
        return apply(reply, op)
    }

    func apply(_ reply: Reply, _ op: Operation) -> Step {
        let action = ReplyWrites(reply, replacing: phase.mark != nil)
        if let confirmed = reply.currentMode {
            mode = confirmed
            returnMode = reply.status?.comebackMode
        }
        switch action {
        case .unresolved: return reset(op, then: .finish)
        case .none: return present(op)
        case .single(let writeAction):
            return write(writeAction, op, then: .present)
        case .split(let first, let rest, let selection):
            guard let origin = phase.mark?.range ?? op.selection,
                  let span = DocumentRange(location: origin.location, length: first.utf16.count),
                  let prefix = SelectedText(range: span, text: first),
                  let caret = DocumentRange(location: span.end, length: 0) else {
                // Without a proven destination only the prefix can be
                // committed. The key was consumed and must not be delegated.
                return write(.commit(first), op, then: .reset)
            }
            op.split = Remainder(prefix: prefix, caret: caret, text: rest,
                                 selection: selection, reply: reply)
            return write(.commit(first), op, then: .present)
        }
    }

    func advance(_ op: Operation) -> Step {
        let next = op.next
        op.next = .finish
        switch next {
        case .finish: return finish(op)
        case .route: return route(op)
        case .retryCharacter: return send(.key, op)
        case .changeMode(let target): return switchMode(target, op)
        case .launchTool: return launchTool(op)
        case .callback: return schedule(op)
        case .applyReply:
            guard let reply = op.reply else { return finish(op) }
            return apply(reply, op)
        case .afterMode:
            op.modeTarget = nil
            if op.key == .kana && op.doubleTap { return reedit(op) }
            return finish(op)
        case .present: return present(op)
        case .schedule: return afterPresentation(op)
        case .resume: return resume(op)
        case .reset: return reset(op, then: .finish)
        case .resetAndRoute: return reset(op, then: .route)
        case .undo:
            guard let preview = op.preview else { return finish(op) }
            return send(.undo(preview.id), op)
        case .rollback: return reset(op, then: .finish)
        }
    }
}
