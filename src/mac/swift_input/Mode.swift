// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

extension Reply {
    var currentMode: InputMode? {
        if status?.activated == false { return .direct }
        return status?.mode ?? mode
    }
}

extension Core {
    func switchMode(_ target: InputMode, _ op: Operation) -> Step {
        op.modeTarget = target
        guard mode != target else {
            op.next = .afterMode
            return advance(op)
        }
        if target == .direct { return send(.turnOff, op) }
        return send(mode == .direct ? .turnOn(target) : .mode(target), op)
    }

    func showMode(_ op: Operation, then next: FollowUp = .afterMode) -> Step {
        op.previousMode = mode
        op.next = next
        op.waiting = .presenting
        return .perform(.present(op.token, .mode(mode)))
    }

    func present(_ op: Operation) -> Step {
        guard active else { return finish(op) }
        if op.key == .eisu && op.doubleTap && op.modeTarget == nil {
            return switchMode(phase.mark == nil ? .direct : .halfASCII, op)
        }
        if mode == .halfASCII && phase.mark == nil { return switchMode(.direct, op) }
        let display: Presentation
        if let reply = op.reply, phase.mark != nil || reply.candidates != nil {
            let list = ListID(number())
            candidate = (list, reply)
            display = .showCandidates(list, reply, live: settings.liveConversion)
        } else {
            let list = candidate?.0 ?? ListID(number())
            candidate = nil
            display = .hideCandidates(list)
        }
        op.waiting = .presenting
        op.next = .schedule
        return .perform(.present(op.token, display))
    }

    func redisplay(_ op: Operation) -> Step {
        guard let (_, reply) = candidate else { return finish(op) }
        // Only re-arm the pending command. Tool launches and URLs from
        // this older presentation have already been handled.
        let list = ListID(number())
        candidate = (list, reply)
        op.reply = reply
        op.waiting = .presenting
        op.next = reservation == nil ? .finish : .callback
        return .perform(.present(op.token, .showCandidates(list, reply, live: settings.liveConversion)))
    }

    func afterPresentation(_ op: Operation) -> Step {
        if op.modeTarget != nil { return showMode(op) }
        if mode != op.previousMode { return showMode(op, then: .launchTool) }
        return launchTool(op)
    }

    func external(_ action: ExternalAction, _ op: Operation, then next: FollowUp) -> Step {
        op.next = next
        op.waiting = .external
        return .perform(.external(op.token, action))
    }

    func registerWord(_ op: Operation) -> Step {
        let tool: Int32 = 3  // Output.WORD_REGISTER_DIALOG
        guard op.protection == .normal else {
            return external(.launch(tool, selection: nil), op, then: .callback)
        }
        op.registration = tool
        op.waiting = .selection
        return .perform(.readSelection(op.token, .normal))
    }

    func launchTool(_ op: Operation) -> Step {
        guard let tool = op.reply?.launchToolMode else { return schedule(op) }
        if tool == 3 { return registerWord(op) }
        return external(.launch(tool, selection: nil), op, then: .callback)
    }

    func schedule(_ op: Operation) -> Step {
        guard let callback = op.reply?.callback, callback.commandType != nil, active else {
            if let (id, _) = reservation {
                reservation = nil
                op.waiting = .scheduling(id)
                return .perform(.schedule(op.token, .cancel(id)))
            }
            return finish(op)
        }
        let delay = callback.delayMilliseconds ?? 0
        if delay == 0 {
            reservation = nil
            return dispatch(callback, op)
        }
        let id = ReservationID(number())
        reservation = (id, callback)
        op.waiting = .scheduling(id)
        let due = op.time + UInt64(delay) * 1_000_000
        return .perform(.schedule(op.token, .reserve(id, callback, atUptimeNanoseconds: due)))
    }

    func dispatch(_ callback: Reply.Callback, _ op: Operation) -> Step {
        op.reply = nil
        switch callback.commandType {
        case 8:  // CONVERT_REVERSE
            guard case .idle = phase else { return finish(op) }
            op.reconversionCallback = callback
            return reedit(op)
        case 9:  // UNDO
            return undo(op)
        case 29:  // APPLY_ZENZ_LIVE_CORRECTION
            guard phase.mark != nil else { return finish(op) }
            return send(.correct(callback), op)
        case nil: return finish(op)
        default: return send(.callback(callback), op)
        }
    }
}
