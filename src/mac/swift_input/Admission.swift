// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// How an input is admitted and begins (#362). Only admits judges whether an
// input may start, by its Admission; refusal says how one turned away is
// answered. What else an input needs is its own (accept).
extension Core {
    // Inside an older call nothing new starts: decided here, before any
    // state changes (#371). The application takes a key.
    func begin(_ input: Input, _ target: Owner, _ now: UInt64) -> Step {
        guard owner == target, blocked(target) else {
            return admits(input, target) ? accept(input, target, now) : refusal(input)
        }
        switch input {
        case .key where active: advanceContext(); return .finish(.passThrough)
        case .click where active:
            cancelTap()
            anchorClick()
            return .idle
        case .submit: return submit(target, now, held: true)
        default: return refusal(input)
        }
    }

    private func admits(_ input: Input, _ target: Owner) -> Bool {
        let owned = active && owner == target, free = owned && stage.context == nil
        let prepared = free && !stage.preparingField
        switch input.admission {
        case .activeOwner: return owned
        case .preparedOwner: return owned && !stage.preparingField
        case .freeOwner: return free
        case .preparedFree: return prepared
        case .editingOwner: return prepared && phase.isEditing
        case .idleOwner: return prepared && phase.isIdle
        case .toolResult(let applies): return applies && prepared && !hasRemainder && !phase.isRecovering
        case .submission: return owner == target && !stage.preparingField && !hasRemainder
        }
    }

    private func refusal(_ input: Input) -> Step {
        switch input {
        case .key, .modifier: return .finish(.passThrough)
        // The operation under way already opens it: one request, one launch.
        case .registerWord: return stage.context != nil && facts.registering ? .idle : .openEmptyWordRegister
        case .mode, .submit, .reedit, .click, .cursor, .toolResult: return .idle
        }
    }

    private func accept(_ input: Input, _ target: Owner, _ now: UInt64) -> Step {
        switch input {
        case .key(let kind): return key(target, kind, now, modifier: false)
        case .modifier(let kind): return key(target, kind, now, modifier: true)
        case .mode(let value):
            let requested: InputMode = value == .halfASCII && phase.mark == nil ? .direct : value
            let context = start(target, .mode(requested), now)
            return awaitHost(context) { (.settings, .refreshSettings(context.token, capabilities)) }
        case .submit: return submit(target, now)
        case .click: return click(target, now)
        case .cursor: return observe(start(target, .cursor, now))
        case .toolResult(let reply): return observe(start(target, .toolResult(reply), now))
        case .registerWord: return registerWord(start(target, .registerWord, now))
        case .reedit: return observe(start(target, .reedit, now))
        }
    }

    // Held inside an older call, a commit still expires the undo (#371).
    private func submit(_ target: Owner, _ now: UInt64, held: Bool = false) -> Step {
        switch stage.submission {
        case .expireUndo:
            advanceContext()
            return .idle
        case .ignore: return .idle
        case .proceed: if held { return .idle }
        }
        switch beginReplacement() {
        case .decline: return .idle
        case .reset, .detach: return detachUnfinishedEdit(start(target, .submit, now))
        case .proceed: break
        }
        advanceContext()
        guard phase.mark != nil else { return .idle }
        return observe(start(target, .submit, now))
    }

    func receive(_ addressed: Addressed, _ token: Token, _ now: UInt64) -> Step {
        switch addressed {
        case .candidate(let action):
            guard active, !blocked(token.owner), stage.context == nil,
                  let (list, shown) = shownCandidates(for: token),
                  list == action.list,
                  let page = shown.candidates, page.category == action.category,
                  page.rows.contains(where: { $0.id == action.id && $0.value.utf16.elementsEqual(action.value.utf16) })
            else { return .idle }
            cancelTap()
            return observe(start(token.owner, .candidate(action), now))
        case .correctionDue(let notice):
            guard active, owner == token.owner, notice.token == token else { return .idle }
            // A blocking retire expired it (retire); checked again here (#371).
            guard !blocked(token.owner) else { return .idle }
            guard let callback = takeCallback(notice) else { return .idle }
            return observe(start(token.owner, .callback(callback), now))
        }
    }

    private func click(_ target: Owner, _ now: UInt64) -> Step {
        cancelTap()
        // A click in setMarkedText changes the next proof, not the result
        // of this write. Preserve the outstanding permit and its completion.
        if anchorWrittenMark() {
            advanceContext()
            return .idle
        }
        switch stage {
        case .preparing:
            anchorClick()
            return .idle
        case .unprepared, .awaitingReset: return .idle
        case .sending where stage.preparingField: return .idle
        case .ready, .host, .sending, .confirmingUndo, .planned, .writing: break
        }
        let busy = stage.context != nil
        let needsReset = stage.needsResetOnDeparture(facts)
        let interrupted = beginReplacement()
        guard case .ready = stage else { return .idle }
        anchorClick()
        if needsReset && !hasRemainder {
            if case .detach = interrupted, let mark = phase.mark { recover(mark) }
            return discardSession(start(target, .click, now))
        }
        guard !busy, candidate != nil else { return busy ? hideExpired(target, now) : .idle }
        return redisplay(start(target, .click, now))
    }

    private func key(_ target: Owner, _ key: KeyKind, _ now: UInt64, modifier: Bool) -> Step {
        let trigger: Trigger = modifier ? .modifier(key) : .key(key)
        if stage.context != nil {
            if modifier || (key == .unmapped && !hasRemainder && !stage.isSplitting) {
                if !modifier { advanceContext() }
                return .finish(.passThrough)
            }
            if !stage.blocksServer && hasRemainder { return .finish(.consumed) }
            let next = beginReplacement()
            switch next {
            case .decline: return .finish(.passThrough)
            case .proceed: break
            case .reset, .detach:
                let context = start(target, trigger, now)
                context.disposition = .passThrough
                if case .detach = next { return detachUnfinishedEdit(context) }
                return detachAfterInterruption(context)
            }
        }
        let context = start(target, trigger, now)
        if key != .kana && key != .eisu && !modifier { cancelTap() }
        if key == .unmapped && !hasRemainder { return delegate(context) }
        return observe(context)
    }
}
