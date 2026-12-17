// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

extension Reply {
    var currentMode: InputMode? {
        if status?.activated == false { return .direct }
        return status?.mode ?? mode
    }
}

extension Reply.Callback {
    var isCorrection: Bool { commandType == 29 }  // APPLY_ZENZ_LIVE_CORRECTION
}

enum CandidateDisplay {
    case staged(previous: ListID?, next: Reply?)
    case unconfirmed(ListID, Reply)
    // The bridge accepted the request; the renderer may not have drawn it yet.
    case shown(ListID, Reply)

    var list: ListID? {
        switch self {
        case .staged(let previous, _): return previous
        case .unconfirmed(let id, _), .shown(let id, _): return id
        }
    }

    var reply: Reply? {
        switch self {
        case .staged(_, let next): return next
        case .unconfirmed(_, let reply), .shown(_, let reply): return reply
        }
    }
}

extension Core {
    func switchMode(_ target: InputMode, _ frame: InputContext) -> Step {
        facts.modeTarget = target
        guard mode != target else {
            return advance(frame, .afterMode)
        }
        returnMode = nil
        if target == .direct { return send(.turnOff, frame) }
        return send(mode == .direct ? .turnOn(target) : .mode(target), frame)
    }

    func showMode(_ frame: InputContext, then next: FollowUp = .afterMode) -> Step {
        facts.previousMode = mode
        let display = Presentation.mode(capabilities.contains(.displayModeSwitch) ? mode : nil)
        return awaitHost(.presenting, frame, then: next, .present(frame.token, display))
    }

    func continuingSuggestion(_ poll: Reply.Callback, _ reply: Reply, _ frame: InputContext) -> ListID? {
        guard case .callback = frame.trigger, case .editing(let mark) = phase,
              frame.token.edit == mark.version, facts.protection == .normal,
              let list = shownCandidateList(for: frame.token), let shown = candidateReply,
              let session = shown.sessionID, session == reply.sessionID,
              shown.privateInput == reply.privateInput, reply.result == nil, reply.deletion == nil,
              shown.candidates?.category == .suggestion, shown.candidates?.rows.isEmpty == false,
              shown.live.correctionPending == true, reply.live.correctionPending == true,
              let display = shown.renderData, !display.isEmpty, display == reply.renderData,
              poll.generation != nil, poll.reading?.isEmpty == false,
              let command = poll.commandData, !command.isEmpty,
              command == shown.callback?.commandData, command == reply.callback?.commandData
        else { return nil }
        return list
    }

    func present(_ frame: InputContext) -> Step {
        guard active else { return finish(frame) }
        if frame.key == .eisu && facts.doubleTap && facts.modeTarget == nil {
            return switchMode(phase.mark == nil ? .direct : .halfASCII, frame)
        }
        if mode == .halfASCII && phase.mark == nil { return switchMode(.direct, frame) }
        if let reply = facts.reply, phase.mark != nil || reply.candidates != nil {
            return requestCandidatePresentation(reply, frame, then: .schedule, reusing: facts.continuedList)
        }
        return awaitHost(.presenting, frame, then: .schedule, .present(frame.token, withdrawCandidates()))
    }

    func redisplay(_ frame: InputContext) -> Step {
        guard let reply = candidateReply else { return schedule(frame) }
        // Returning to this field is a new activation, not an in-place redraw.
        let list: ListID?
        if case .click = frame.trigger { list = shownCandidateList(for: frame.token) } else { list = nil }
        return requestCandidatePresentation(reply, frame, then: .callback, reusing: list)
    }

    func afterPresentation(_ frame: InputContext) -> Step {
        if facts.modeTarget != nil { return showMode(frame) }
        if mode != facts.previousMode { return showMode(frame, then: .launchTool) }
        return launchTool(frame)
    }

    func external(_ action: ExternalAction, _ frame: InputContext, then next: FollowUp) -> Step {
        awaitHost(.external, frame, then: next, .external(frame.token, action))
    }

    func registerWord(_ frame: InputContext) -> Step {
        let tool: Int32 = 3  // Output.WORD_REGISTER_DIALOG
        guard facts.protection == .normal else {
            return external(.launch(tool, selection: nil), frame, then: .callback)
        }
        facts.registration = tool
        return awaitHost(.selection, frame, .readSelection(frame.token, .normal))
    }

    func launchTool(_ frame: InputContext) -> Step {
        guard let tool = facts.reply?.launchToolMode else { return schedule(frame) }
        if tool == 3 { return registerWord(frame) }
        return external(.launch(tool, selection: nil), frame, then: .callback)
    }

    func schedule(_ frame: InputContext) -> Step {
        if facts.reply == nil, let pending = currentReservation {
            guard case .activate = frame.trigger else { return finish(frame) }
            return reserve(pending.callback, due: pending.due, frame)
        }
        guard let callback = facts.reply?.callback, callback.commandType != nil, active else {
            if let id = reservation?.id {
                reservation = nil
                return awaitHost(.scheduling(id), frame, .schedule(frame.token, .cancel(id)))
            }
            return finish(frame)
        }
        let delay = callback.delayMilliseconds ?? 0
        if delay == 0 {
            reservation = nil
            return dispatch(callback, frame)
        }
        let due = frame.time + UInt64(delay) * 1_000_000
        return reserve(callback, due: due, frame)
    }

    func reserve(_ callback: Reply.Callback, due: UInt64, _ frame: InputContext) -> Step {
        let id = ReservationID(number())
        reservation = (id, callback, due, phase.mark?.version)
        return awaitHost(.scheduling(id), frame, .schedule(frame.token, .reserve(id, callback, atUptimeNanoseconds: due)))
    }

    func dispatch(_ callback: Reply.Callback, _ frame: InputContext) -> Step {
        facts.reply = nil
        if callback.isCorrection {
            guard phase.mark != nil else { return finish(frame) }
            return send(.correct(callback), frame)
        }
        switch callback.commandType {
        case 8:  // CONVERT_REVERSE
            guard case .idle = phase else { return finish(frame) }
            facts.reconversionCallback = callback
            return reedit(frame)
        case 9:  // UNDO
            return undo(frame)
        case nil: return finish(frame)
        default: return send(.callback(callback), frame)
        }
    }
}
