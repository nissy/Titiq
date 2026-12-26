// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

extension Core {
    // A native edit during setMarkedText could erase the part the converter
    // has already committed. After the call, mapped keys go to the converter
    // as usual. An unmapped physical edit cannot go there (#226).
    func keepsHeldKey(_ target: Owner, risk: KeyKind.MarkRisk, unmapped: Bool) -> Bool {
        guard active, owner == target else { return false }
        guard writingHeld || (unmapped && (phase.mark?.held ?? 0) > 0)
        else { return false }
        return risk.replaces(protected: facts.privacy == .protected || phase.mark?.metProtection == true)
    }
}

// How an input is admitted and begins (#362). Only admits judges whether an
// input may start, by its Admission; refusal says how one turned away is
// answered. What else an input needs is its own (accept).
extension Core.Reduction {
    // Check the same rule for events that enter here directly. Inside an
    // older call nothing new starts, before any state changes (#371).
    func begin(_ input: Input, _ target: Owner, _ now: UInt64, after: FollowingInput? = nil) -> Step {
        if case .key(let key) = input, keepsKey(key, target) { return .finish(.consumed) }
        if let after {
            guard case .key(.character) = input, !blocked(target), !admission.busy,
                  admits(input, target), !core.hasRemainder, after.take(in: core)
            else { return .finish(.consumed) }
            core.cancelTap()
            let frame = start(target, .key(.character), now)
            frame.following = after
            frame.disposition = .consumed
            core.facts.followingFrom = after
            return core.observe(frame)
        }
        guard core.owner == target, blocked(target) else {
            return admits(input, target) ? accept(input, target, now) : refusal(input)
        }
        switch input {
        case .key where core.active: core.advanceContext(); return .finish(.passThrough)
        // A click moves the caret: what is shown or being prepared must be
        // proven again. Inside an older call it is all a click does (#371).
        case .click where core.active:
            core.cancelTap()
            anchorClick()
            return .idle
        case .submit: return submit(target, now, held: true)
        default: return refusal(input)
        }
    }

    private func keepsKey(_ key: KeyKind, _ target: Owner) -> Bool {
        let risk = press?.delegated.markRisk ?? key.markRisk
        if core.keepsHeldKey(target, risk: risk, unmapped: key == .unmapped) { return true }
        guard core.active, core.owner == target, core.phase.refusedMark != nil,
              admission.busy || blocked(target) || admission.preparingField else { return false }
        return risk.replaces(protected: core.facts.protection == .protected)
    }

    private func admits(_ input: Input, _ target: Owner) -> Bool {
        if core.settingsUnread { return admitsUnread(input, target) }
        let owned = core.active && core.owner == target, free = owned && !admission.busy
        let prepared = free && !admission.preparingField
        switch input.admission {
        case .activeOwner: return owned
        case .preparedOwner: return owned && !admission.preparingField
        case .freeOwner: return free
        case .preparedFree: return prepared
        case .editingOwner: return prepared && core.phase.isEditing
        case .idleOwner: return prepared && core.phase.isIdle
        case .toolResult(let applies): return applies && prepared && !core.hasRemainder && !core.phase.isRecovering
        case .submission: return core.owner == target && !admission.preparingField && !core.hasRemainder
        }
    }

    // The settings are unread: only a key that finds a mark begins, a click,
    // which makes its place doubtful, and what switches the mode (#478).
    private func admitsUnread(_ input: Input, _ target: Owner) -> Bool {
        guard core.active, core.owner == target, !admission.preparingField else { return false }
        switch input {
        case .click: return true
        case .native: return !admission.busy && core.phase.refusedMark != nil
        case .key(.kana), .key(.eisu), .mode: return true
        case .key(.unmapped): return false
        case .key: return core.phase.mark != nil || core.phase.refusedMark != nil || core.holdsUnsent
        case .submit: return core.holdsUnsent
        case .modifier, .cursor, .reedit, .toolResult, .registerWord: return false
        }
    }

    private func refusal(_ input: Input) -> Step {
        switch input {
        case .key, .modifier: return .finish(.passThrough)
        case .native: return .finish(.consumed)
        // The operation under way already opens it: one request, one launch.
        case .registerWord: return admission.busy && core.facts.registering ? .idle : .openEmptyWordRegister
        case .mode, .submit, .reedit, .click, .cursor, .toolResult: return .idle
        }
    }

    // As with the converter running, but only here: in the middle of another
    // operation the mode is shown when that one ends.
    private func switchUnasked(to mode: InputMode, _ input: Input, _ target: Owner, _ now: UInt64) -> Step {
        core.switchUnasked(to: mode)
        guard admission.ready else { return input.isKey ? .finish(.consumed) : .idle }
        let trigger: Trigger
        if case .key(let key) = input { trigger = .key(key) } else { trigger = .mode(mode) }
        return core.finish(start(target, trigger, now))
    }

    private func accept(_ input: Input, _ target: Owner, _ now: UInt64) -> Step {
        if core.settingsUnread || core.phase.refusedMark != nil, let mode = core.modeAsked(by: input) {
            return switchUnasked(to: mode, input, target, now)
        }
        switch input {
        case .native(let kind): return nativeKey(target, kind, now)
        case .key(let kind), .modifier(let kind): return key(target, kind, now, modifier: !input.isKey)
        case .mode(let value):
            let context = start(target, .mode(core.switched(to: value)), now)
            return core.awaitHost(context) { (.settings, .refreshSettings(context.token, core.capabilities)) }
        case .submit: return submit(target, now)
        case .click: return click(target, now)
        case .cursor: return core.observe(start(target, .cursor, now))
        case .toolResult(let reply): return core.observe(start(target, .toolResult(reply), now))
        case .registerWord: return core.registerWord(start(target, .registerWord, now))
        case .reedit: return core.observe(start(target, .reedit, now))
        }
    }

    private func nativeKey(_ target: Owner, _ kind: KeyKind, _ now: UInt64) -> Step {
        guard core.phase.refusedMark != nil else { return .finish(.consumed) }
        core.cancelTap()
        let trigger = Trigger.key(kind == .escape ? .escape : .unmapped)
        return core.observe(start(target, trigger, now, native: kind))
    }

    // Held inside an older call, a commit still expires the undo (#371).
    private func submit(_ target: Owner, _ now: UInt64, held: Bool = false) -> Step {
        switch admission.submission {
        case .expireUndo:
            core.advanceContext()
            return .idle
        case .ignore: return .idle
        case .proceed: if held { return .idle }
        }
        switch beginReplacement() {
        case .decline: return .idle
        case .reset, .detach: return detachUnfinishedEdit(start(target, .submit, now))
        case .proceed: break
        }
        core.advanceContext()
        guard core.phase.mark != nil else { return .idle }
        return core.observe(start(target, .submit, now))
    }

    func receive(_ addressed: Addressed, _ token: Token, _ now: UInt64) -> Step {
        switch addressed {
        case .candidate(let action):
            guard core.active, !blocked(token.owner), !admission.busy,
                  let (list, shown) = core.shownCandidates(for: token),
                  list == action.list,
                  let page = shown.candidates, page.category == action.category,
                  page.rows.contains(where: { $0.id == action.id && $0.value.utf16.elementsEqual(action.value.utf16) })
            else { return .idle }
            core.cancelTap()
            return core.observe(start(token.owner, .candidate(action), now))
        case .correctionDue(let notice):
            guard let callback = takeCallback(notice, addressedTo: token) else { return .idle }
            return core.observe(start(token.owner, .callback(callback), now))
        }
    }

    private func click(_ target: Owner, _ now: UInt64) -> Step {
        core.cancelTap()
        // A click in setMarkedText changes the next proof, not the result
        // of this write. Preserve the outstanding permit and its completion.
        if anchorWrittenMark() {
            core.advanceContext()
            return .idle
        }
        let before = admission
        if core.settingsUnread, before.ready {
            anchorClick()
            return .idle
        }
        switch before.click {
        case .anchor:
            anchorClick()
            return .idle
        case .ignore: return .idle
        case .interrupt: break
        }
        let busy = before.busy
        _ = beginReplacement()
        // The stage the replacement left, read again.
        guard admission.ready else { return .idle }
        anchorClick()
        if before.needsReset && !core.hasRemainder {
            // The reset takes the mark's reading from the session: only
            // recovery keeps the mark from the next key's answer (#399).
            if let mark = core.phase.mark { core.recover(mark) }
            return core.discardSession(start(target, .click, now))
        }
        guard !busy, core.candidate != nil else { return busy ? hideExpired(target, now) : .idle }
        return core.redisplay(start(target, .click, now))
    }

    private func key(_ target: Owner, _ key: KeyKind, _ now: UInt64, modifier: Bool) -> Step {
        let trigger: Trigger = modifier ? .modifier(key) : .key(key)
        if key != .kana && key != .eisu && !modifier { core.cancelTap() }
        if admission.busy, let answer = overtake(target, key, now, trigger, modifier: modifier) { return answer }
        let context = start(target, trigger, now)
        if key == .unmapped && !core.hasRemainder { return core.delegate(context) }
        return core.observe(context)
    }

    // A key while an operation is under way. Nil once that operation retired
    // and the key begins as usual.
    private func overtake(_ target: Owner, _ key: KeyKind, _ now: UInt64, _ trigger: Trigger,
                          modifier: Bool) -> Step? {
        if modifier || (key == .unmapped && !core.hasRemainder && !admission.splitting) {
            if !modifier { core.advanceContext() }
            return .finish(.passThrough)
        }
        if !admission.blocksServer && core.hasRemainder { return .finish(.consumed) }
        if key == .kana || key == .eisu, core.mode == .hiragana, keepTyping(for: key, at: now) {
            return .finish(.consumed)
        }
        let unwritten = admission.unwritten(key)
        if case .commits = unwritten { return .finish(.consumed) }
        let next = beginReplacement(byKey: true)
        return replace(unwritten, next, target, trigger, now)
    }

    private func replace(_ unwritten: Unwritten, _ next: Replacement, _ target: Owner,
                         _ trigger: Trigger, _ now: UInt64) -> Step? {
        switch (unwritten, next) {
        case (_, .decline): return .finish(.passThrough)
        case (.initial(let caret, let revision), _):
            let frame = start(target, trigger, now)
            // Even a refused continuation owes a reset until it reaches
            // the converter. A third key must not inherit the old reading.
            core.facts.initialCaret = caret
            guard frame.key == .character, core.revision == revision,
                  core.capabilities.contains([.selectedRange, .explicitReplacement]) else {
                return core.endUnwritten(frame)
            }
            return core.observe(frame)
        case (.endsFirst, _): return core.endUnwritten(start(target, trigger, now))
        case (.converts(let selected), _): return core.continueSelection(selected, start(target, trigger, now))
        case (_, .proceed), (.goesOn, _): return nil
        case (.none, .reset), (.none, .detach), (.commits, _):
            let context = start(target, trigger, now)
            context.disposition = .passThrough
            if case .detach = next { return detachUnfinishedEdit(context) }
            return detachAfterInterruption(context)
        }
    }
}

// What the admission flows read of the stage: values only, made each time
// it is read (Core.Reduction.admission). Nothing in it reaches the running
// operation, its context or its call (#360).
struct AdmissionState {
    // What a click does before it interrupts anything.
    enum Click { case anchor, ignore, interrupt }
    let busy: Bool
    let ready: Bool
    let preparingField: Bool
    let splitting: Bool
    let blocksServer: Bool
    let needsReset: Bool
    private let committingRaw: Bool
    private let unwritten: Unwritten
    let submission: Submission
    let click: Click

    // Only a key whose answer always writes goes on: with any other the
    // reading not shown would stay behind the text the field shows.
    func unwritten(_ key: KeyKind) -> Unwritten {
        switch key {
        case .unmapped: .none
        case .character, .shiftCharacter, .backslash, .space, .return, .delete, .escape, .tab, .arrow: unwritten
        // A further Eisu keeps direct input. It must not retire the pair
        // between the raw commit request and the field accepting it (#408).
        case .eisu where committingRaw: .commits
        case .eisu, .kana, .other, .directCommand:
            switch unwritten {
            case .none, .commits, .initial: unwritten
            case .goesOn, .endsFirst, .converts: .endsFirst
            }
        }
    }

    @MainActor
    init(_ stage: EditStage, _ evidence: EditEvidence) {
        busy = stage.context != nil
        if case .ready = stage { ready = true } else { ready = false }
        preparingField = stage.preparingField
        splitting = stage.isSplitting
        blocksServer = stage.blocksServer
        needsReset = stage.needsResetOnDeparture(evidence)
        committingRaw = evidence.doubleTap && stage.context?.key == .eisu
        unwritten = stage.unwritten(evidence)
        submission = stage.submission
        switch stage {
        case .preparing: click = .anchor
        case .unprepared, .awaitingReset: click = .ignore
        case .sending where stage.preparingField: click = .ignore
        case .sending(.idle, let call):
            // A click invalidates the position. Let the reset finish and
            // recheck it before the key goes to the application.
            if case .delegateRemainder = call.next { click = .anchor } else { click = .interrupt }
        case .ready, .host, .sending, .confirmingUndo, .planned, .writing: click = .interrupt
        }
    }
}
