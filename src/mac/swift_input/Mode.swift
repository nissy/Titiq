// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

extension Reply {
    var currentMode: InputMode? {
        if status?.activated == false { return .direct }
        return status?.mode ?? mode
    }
}

private extension InputMode {
    var isLatin: Bool { self == .direct || self == .halfASCII }
}

extension Reply.Callback {
    var isCorrection: Bool { action == .correction }
}

// The mode in force and the one a temporary mode returns to. Both outlive an
// operation, and so does the mode the host was last asked to show (at first
// the one the settings name, which the host is taken to show): a change
// cut short before its display leaves that to the next operation (#403).
@MainActor
final class ModeRecord {
    var current: InputMode { didSet { if current != oldValue { told = nil } } }
    var comeback: InputMode?
    private var asked: InputMode
    // What the host says it shows, whether or not Titiq goes along with it.
    // Known until the mode changes or is shown.
    private var told: InputMode?
    // The mode chosen while the converter could not be told. It goes ahead of
    // the next request that would be answered with another one, and outlives a
    // reset: a new session begins in no mode the user chose (#478).
    var owed: InputMode?

    init(_ mode: InputMode) {
        current = mode
        asked = mode
    }

    // Both Latin modes have one name in macOS.
    var unshown: Bool {
        if let told { return told != current && !(told.isLatin && current.isLatin) }
        return current != asked
    }

    func hostShows(_ mode: InputMode) { told = mode }

    // Recorded as the host is asked, whatever it answers: a host that cannot
    // show the mode is not asked again, nor is it for a notice it sends back.
    func present() -> Presentation {
        asked = current
        told = nil
        return .mode(current)
    }
}

// Only presses made before the same continuing mark. Kana needs a
// separate action only for a pair. Eisu must switch before its second tap.
enum DeferredModeKey {
    case kanaPair(UInt64)
    enum Following {
        case kana(UInt64)
        case eisu(UInt64, third: UInt64?)
    }

    case eisu(UInt64, second: Following?)
    case returnToKana(UInt64)
    case eisuPair(UInt64)

    // Do not replace the pending mark or the mode request. The same
    // physical sequence may span both operations.
    mutating func append(_ key: KeyKind, at time: UInt64) -> Bool {
        guard case .eisu(let first, let second) = self else { return false }
        switch (key, second) {
        case (.kana, nil): self = .eisu(first, second: .kana(time))
        case (.eisu, nil): self = .eisu(first, second: .eisu(time, third: nil))
        case (.eisu, .eisu(let next, nil)): self = .eisu(first, second: .eisu(next, third: time))
        default: return false
        }
        return true
    }

    var press: (KeyKind, UInt64) {
        switch self {
        case .kanaPair(let time), .returnToKana(let time): return (.kana, time)
        case .eisu(let time, _), .eisuPair(let time): return (.eisu, time)
        }
    }
}

extension Core {
    var mode: InputMode {
        get { modes.current }
        set { modes.current = newValue }
    }
    var returnMode: InputMode? {
        get { modes.comeback }
        set { modes.comeback = newValue }
    }

    // A field that cannot show the mode leaves it for one that can.
    private var showsMode: Bool { capabilities.contains(.displayModeSwitch) }
    var modeUnshown: Bool { showsMode && modes.unshown }

    // What to send for this request: the mode owed goes first where the
    // converter would answer with a mode of its own, not the user's.
    func afterOwedMode(_ request: Request) -> [Request] {
        // Turning off would commit the reading there.
        guard let owed = modes.owed, request.kind.mayAnswerMode, owed != .direct || phase.mark == nil
        else { return [request] }
        return [Request(token: request.token, id: RequestID(number()), kind: .mode(owed),
                        revision: request.revision, context: request.context, edit: request.edit), request]
    }

    func modePaid() { modes.owed = nil }

    // The mode an input asks for in a field whose settings are unread.
    func modeAsked(by input: Input) -> InputMode? {
        switch input {
        case .key(.kana): .hiragana
        case .key(.eisu): phase.mark == nil ? .direct : .halfASCII
        case .mode(let value): switched(to: value)
        case .key, .native, .modifier, .submit, .reedit, .click, .cursor, .registerWord, .toolResult: nil
        }
    }

    // Both Latin modes have one name in macOS. In direct input it is the mode
    // already in force, whatever mark is still to be ended: macOS may send
    // back the mode it was asked to show (#403).
    func switched(to value: InputMode) -> InputMode {
        value == .halfASCII && (mode == .direct || phase.mark == nil) ? .direct : value
    }

    // Neither the converter nor the field is asked, and the mark stays: only
    // the mode changes, and is owed.
    func switchUnasked(to target: InputMode) {
        cancelTap()
        guard mode != target else { return }
        returnMode = nil
        mode = target
        modes.owed = target
    }

    func showMode(_ frame: InputContext, then next: FollowUp = .afterMode) -> Step {
        guard showsMode else { return advance(frame, next) }
        return awaitHost(frame, then: next) { (.presenting, .present(frame.token, modes.present())) }
    }

    func routeModeKey(_ key: KeyKind, _ frame: InputContext) -> Step {
        if let deferred = frame.afterTyping {
            guard continues(frame), case .editing(let mark) = phase,
                  !mark.anchored, !facts.invalidated else { return finish(frame) }
            return resumeModeKey(deferred, frame)
        }
        tap(key, frame)
        if key == .kana { return switchMode(.hiragana, frame) }
        if facts.doubleTap { return send(.commitRaw, frame) }
        return switchMode(phase.mark == nil ? .direct : .halfASCII, frame)
    }

    private func resumeModeKey(_ key: DeferredModeKey, _ frame: InputContext) -> Step {
        switch key {
        case .kanaPair: return reedit(frame)
        case .returnToKana:
            tap(.kana, frame)
            return switchMode(.hiragana, frame)
        case .eisu: return switchMode(.halfASCII, frame)
        case .eisuPair:
            facts.doubleTap = true
            return send(.commitRaw, frame)
        }
    }

    // The host can change protection or invalidate the edit while
    // preparing the request, after the mode key has been observed.
    func allowsDeferredEisu(_ call: Exchange, _ request: Request) -> Bool {
        guard call.context.afterTyping != nil else { return true }
        switch request.kind {
        case .mode, .commitRaw:
            return continues(call.context) && !facts.invalidated && request.context.text == call.request.context.text
        default: return true
        }
    }

    // A second Eisu press can only follow the successful mode request.
    func resumeEisu(_ frame: InputContext, switched: Bool) {
        guard case .eisu(let first, let second) = frame.afterTyping,
              switched, continues(frame), !facts.invalidated else { return }
        // Count both presses before observing again. A cancelled second
        // observation must never let a third press reuse the first.
        _ = tap(.eisu, at: first)
        switch second {
        case nil: break
        case .kana(let time):
            cancelTap()
            facts.nextModeKey = .returnToKana(time)
        case .eisu(let time, let third):
            // A pair ends composition in direct mode. A further Eisu
            // press keeps that mode; it cannot commit the reading twice.
            if tap(.eisu, at: time) {
                facts.nextModeKey = .eisuPair(time)
            } else if let third, tap(.eisu, at: third) {
                facts.nextModeKey = .eisuPair(third)
            }
        }
    }

    func switchMode(_ target: InputMode, _ frame: InputContext) -> Step {
        facts.modeTarget = target
        guard mode != target else {
            return advance(frame, .afterMode)
        }
        returnMode = nil
        if target == .direct { return send(.turnOff, frame) }
        return send(mode == .direct ? .turnOn(target) : .mode(target), frame)
    }

    // A new list is the default. A shown list keeps its ID only when the
    // same list is presented again in the same activation (redisplay on a
    // click) or a correction poll proves it continues (continuingSuggestion).
    // Identical rows alone never identify a list.
    private func showCandidates(_ reply: Reply, _ frame: InputContext, then next: FollowUp,
                                keeping previous: ListID? = nil) -> Step {
        requestCandidates(previous ?? ListID(number()), reply, frame, then: next)
    }

    // The same pending suggestion list, republished by a correction poll
    // while the pointer may be down. Every piece of proof must match.
    func continuingSuggestion(_ poll: Reply.Callback, _ reply: Reply, _ frame: InputContext) -> ListID? {
        guard case .callback = frame.trigger, case .editing(let mark) = phase,
              frame.token.edit == mark.version, facts.protection == .normal,
              let (list, shown) = shownCandidates(for: frame.token),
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
        if mode == .halfASCII && restingMode == mode && phase.mark == nil { return switchMode(.direct, frame) }
        if let reply = facts.reply, phase.mark != nil || reply.candidates != nil {
            return showCandidates(reply, frame, then: .schedule, keeping: facts.continuedList)
        }
        return awaitHost(frame, then: .schedule) { (.presenting, .present(frame.token, withdrawCandidates())) }
    }

    func redisplay(_ frame: InputContext) -> Step {
        guard let reply = candidateReply else { return schedule(frame) }
        // Returning to the field is a new activation, not a redraw in place.
        var keeping: ListID?
        if case .click = frame.trigger { keeping = shownCandidates(for: frame.token)?.0 }
        return showCandidates(reply, frame, then: .callback, keeping: keeping)
    }

    func afterPresentation(_ frame: InputContext) -> Step {
        if facts.modeTarget != nil { return showMode(frame) }
        if modeUnshown { return showMode(frame, then: .launchTool) }
        return launchTool(frame)
    }

    func external(_ action: ExternalAction, _ frame: InputContext, then next: FollowUp) -> Step {
        awaitHost(frame, then: next) { (.external, .external(frame.token, action)) }
    }

    func registerWord(_ frame: InputContext) -> Step {
        guard facts.privacy == .normal else {
            return external(.registerWord(selection: nil), frame, then: .callback)
        }
        facts.registering = true
        return awaitHost(frame) { (.selection, .readSelection(frame.token, .normal)) }
    }

    func launchTool(_ frame: InputContext) -> Step {
        guard let tool = facts.reply?.launchTool else { return schedule(frame) }
        switch tool {
        case .config: return external(.launch(.config), frame, then: .callback)
        case .dictionary: return external(.launch(.dictionary), frame, then: .callback)
        case .wordRegister: return registerWord(frame)
        }
    }

    func schedule(_ frame: InputContext) -> Step {
        if holdsUnsent, phase.isEditing {
            return facts.reply?.unsent == .ready ? finish(frame) : scheduleUnsent(frame)
        }
        if facts.reply == nil, let pending = reservation, pending.edit == phase.mark?.version {
            guard case .activate = frame.trigger else { return finish(frame) }
            return reserve(pending.callback, due: pending.due, frame)
        }
        guard let callback = facts.reply?.callback, callback.action != nil, active else {
            if let id = reservation?.id {
                return awaitHost(frame) {
                    clearReservation()
                    return (.scheduling(id), .schedule(frame.token, .cancel(id)))
                }
            }
            return finish(frame)
        }
        let delay = callback.delayMilliseconds ?? 0
        if delay == 0 {
            clearReservation()
            return dispatch(callback, frame)
        }
        let due = frame.time + UInt64(delay) * 1_000_000
        return reserve(callback, due: due, frame)
    }

    func dispatch(_ callback: Reply.Callback, _ frame: InputContext) -> Step {
        facts.reply = nil
        switch callback.action {
        case .reconvert:
            guard case .idle = phase else { return finish(frame) }
            facts.reconversionCallback = callback
            return reedit(frame)
        case .undo:
            return undo(frame)
        case .correction:
            guard phase.mark != nil, !callback.looksForConverter else { return finish(frame) }
            return send(.correct(callback), frame)
        case .other: return send(.callback(callback), frame)
        case nil: return finish(frame)
        }
    }

    // A mode change finished. A second kana tap re-edits what it continues.
    func afterMode(_ frame: InputContext) -> Step {
        facts.modeTarget = nil
        if frame.key == .kana && facts.doubleTap && continues(frame) { return reedit(frame) }
        return finish(frame)
    }
}

extension Core {
    // A change of mode, or a commit the host asked for.
    func modeAnswered(_ answer: ModeAnswer, _ reply: Reply, _ succeeded: Bool,
                      _ frame: InputContext) -> Step {
        if case .turnOn(let target) = answer { return send(.mode(target), frame) }
        if let target = answer.mode { modes.owed = succeeded ? nil : target }
        if reply.error == .restoreFailed, let mark = phase.mark, !awaitsInputAfterReturn(mark, frame) {
            return restoreFailed(frame)
        }
        switch answer {
        case .mode(let target):
            resumeEisu(frame, switched: succeeded && reply.consumed != false)
            mode = target
            return showMode(frame)
        case .turnOff: mode = .direct
        case .turnOn, .submit: break
        }
        // A host commit cannot carry candidates or an undo target into
        // the field the application may be about to select.
        facts.reply = nil
        // A mark the user left is none of the session's: the mode changes
        // without a write for it (Core.routeSight).
        if phase.mark?.left == true { return present(frame) }
        let fallback = !succeeded || (facts.modeTarget == nil && reply.result == nil)
        if fallback, let mark = phase.mark {
            // A held prefix still requires the original mark (#211).
            return write(.commit(mark.text), frame, then: .reset, held: mark.held)
        }
        guard succeeded, let result = reply.result else {
            if phase.mark != nil, let start = MarkedRange(cursor: 0, in: "") {
                let (next, held) = holding(.mark("", selection: start))
                return write(next, frame, then: .present, held: held)
            }
            return present(frame)
        }
        let (action, held) = holding(.commit(result.text))
        return write(action, frame, then: .present, held: held)
    }
}

// The requests whose answer changes the mode or commits for the host
// (Core.modeAnswered): only these reach its commit (#360).
enum ModeAnswer {
    case turnOn(InputMode)
    case mode(InputMode)
    case turnOff
    case submit

    // The mode the converter is in once this succeeded.
    var mode: InputMode? {
        switch self {
        case .mode(let target): target
        case .turnOff: .direct
        case .turnOn, .submit: nil
        }
    }
}
