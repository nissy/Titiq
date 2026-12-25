// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqSplitMark

extension Core {
    func observe(_ frame: InputContext, then next: FollowUp = .finish) -> Step {
        awaitHost(frame, then: next) { (.observation, .observe(frame.token)) }
    }

    func check(_ proof: Proof, _ purpose: CheckPurpose, _ frame: InputContext) -> Step {
        awaitHost(frame) { (.checking(purpose), .check(frame.token, proof)) }
    }

    private func canReadContext(_ frame: InputContext) -> Bool {
        (phase.mark == nil || facts.typingTarget != nil) && facts.privacy == .normal
            && capabilities.contains([.selectedRange, .surroundingText])
    }

    func send(_ kind: Request.Kind, _ frame: InputContext, then next: FollowUp = .finish) -> Step {
        let options = InputSettings(mode: mode, liveConversion: settings.liveConversion,
                                    correctionContext: settings.correctionContext,
                                    yenAsBackslash: settings.yenAsBackslash)
        let context = RequestContext(settings: options, capabilities: capabilities,
            text: facts.privacy == .protected ? .protected : .normal(preceding: nil, correctionPreceding: nil),
            privateInput: nil)
        var request = Request(token: frame.token, id: RequestID(number()), kind: kind,
                              revision: revision, context: context)
        request.edit = phase.mark?.version.edit
        if case .resetContext = kind, case .activate(let changed) = frame.trigger {
            request.changingOwner = changed
        }
        if case .key = kind {
            request.typingTarget = facts.typingTarget
            if !facts.restoring, canReadContext(frame) {
                request.precedingLength = facts.correctionLength
            }
        }
        if case .reconvert = kind { request.reconversionCallback = facts.reconversionCallback }
        return self.request(request, frame, then: next)
    }

    func routeTrigger(_ frame: InputContext) -> Step {
        switch frame.trigger {
        case .activate, .click: return redisplay(frame)
        case .cursor, .deactivate: return finish(frame)
        case .registerWord: return registerWord(frame)
        case .toolResult(let reply): return applyToolResult(reply, frame)
        case .submit: return phase.mark == nil ? finish(frame) : send(.submit, frame)
        case .mode(let target): return switchMode(target, frame)
        case .reedit: return reedit(frame)
        case .candidate(let action): return send(.candidate(action), frame)
        case .callback(let correction):
            return dispatch(correction, frame)
        case .key(let key), .modifier(let key): return routeKey(key, frame)
        }
    }

    // A tool's text did not come from the converter: the caret leaves what
    // Titiq committed, as with a key to the application.
    private func applyToolResult(_ reply: Reply, _ frame: InputContext) -> Step {
        guard let result = reply.result else { return finish(frame) }
        advanceContext(within: frame)
        facts.reply = reply
        facts.fallOutOfStep()
        let (action, held) = holding(.commit(result.text))
        // The session still holds the reading of the mark replaced (#402).
        return write(action, frame, then: phase.mark == nil ? .present : .reset, held: held)
    }

    // What each key does, the same for a key and a modifier (#360).
    private func routeKey(_ key: KeyKind, _ frame: InputContext) -> Step {
        // Only a key that overtook the conversion of a selection has one here.
        if let selected = facts.selected { return compare(selected, frame) }
        switch key {
        case .unmapped: return delegate(frame)
        case .kana, .eisu: return routeModeKey(key, frame)
        case .backslash:
            if mode == .direct && settings.yenAsBackslash {
                // The converter never sees this character.
                advanceContext()
                return write(.commit("\\"), frame, then: .finish)
            }
        case .space, .return, .character, .escape, .delete, .shiftCharacter,
             .arrow, .tab, .directCommand, .other: break
        }
        if mode == .direct && key != .directCommand { return delegate(frame) }
        if settings.correctionContext && canReadContext(frame) {
            return send(.testKey, frame)
        }
        return send(.key, frame)
    }

    func delegate(_ frame: InputContext) -> Step {
        if facts.followingFrom != nil { return finish(frame) }
        // A native edit could replace the entire mark, including the part
        // already committed by the converter (#348). Leave it for a retry.
        if case .key = frame.trigger, frame.isReplacing, heldMark != nil { return finish(frame) }
        if case .key(let key) = frame.trigger { advanceContext(delegatingDelete: key == .delete) }
        frame.disposition = .passThrough
        return finish(frame)
    }

    // A server answer goes on by the kind of request it answers: the
    // session's reset, a change of mode or a commit to the host, or a
    // conversion. Whether it succeeded is decided here, once (#360).
    func received(_ response: ServerResponse, _ frame: InputContext, then next: FollowUp) -> Step {
        let (reply, kind) = (response.reply, response.kind)
        let succeeded = reply.sent && (reply.error == nil || reply.error == .success)
        switch kind {
        case .resetContext: return resetAnswered(succeeded, frame, then: next)
        case .testKey:
            // Only used without a composition. A missing context hint does
            // not determine whether the actual key was handled.
            if succeeded { facts.correctionLength = reply.live.precedingTextRequestLength ?? 0 }
            return send(.key, frame)
        case .prepareUndo: return preview(reply, frame)
        case .undo: return finish(frame) // Handled by the approval transition.
        case .turnOn(let target): return modeAnswered(.turnOn(target), reply, succeeded, frame)
        case .mode(let target): return modeAnswered(.mode(target), reply, succeeded, frame)
        case .turnOff: return modeAnswered(.turnOff, reply, succeeded, frame)
        case .submit: return modeAnswered(.submit, reply, succeeded, frame)
        case .key, .toggleKana, .commitRaw, .correct, .callback, .candidate, .reconvert:
            return converted(reply, kind, succeeded, frame)
        }
    }

    func resetAnswered(_ succeeded: Bool, _ frame: InputContext, then next: FollowUp) -> Step {
        if case .delegateRemainder = next {
            if continues(frame) {
                frame.disposition = .passThrough
                return finish(frame)
            }
            guard succeeded, facts.privacy == .normal, !facts.invalidated, facts.selection != nil
            else { return finish(frame) }
            return observe(frame, then: next)
        }
        if facts.initialCaret != nil {
            facts.typingTarget = nil
            if case .delegateInitial = next {
                return succeeded && continues(frame) ? observe(frame, then: next) : finish(frame)
            }
            facts.initialCaret = nil
        }
        // Client invalidates the replay log before contacting the server.
        // Even a failed reset must not skip the new field's policy.
        if !succeeded {
            frame.following = nil
            switch next {
            case .prepare, .route, .observeFreshKey, .present: break
            case .resume:
                // EnsureCallCommand invalidates history even on failure.
                // The unsent key still needs the host-side recovery proof of
                // a mark, if there is one.
                guard phase.mark == nil || phase.isRecovering else { return finish(frame) }
            case .finish, .delegateInitial, .delegateRemainder, .retryCharacter, .afterMode, .schedule,
                 .reset, .restart, .applyReply, .launchTool, .callback: return finish(frame)
            }
        }
        return advance(frame, next)
    }

    // A change of mode, or a commit the host asked for.
    private func modeAnswered(_ answer: ModeAnswer, _ reply: Reply, _ succeeded: Bool,
                              _ frame: InputContext) -> Step {
        if case .turnOn(let target) = answer { return send(.mode(target), frame) }
        if reply.error == .restoreFailed && phase.mark != nil { return restoreFailed(frame) }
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

    // A conversion's answer: what the key, the list or the correction made.
    private func converted(_ reply: Reply, _ kind: Request.Kind, _ succeeded: Bool,
                           _ frame: InputContext) -> Step {
        if reply.error == .restoreFailed {
            if case .correct = kind {
                // Never finish the user's mark from a timer.
                if let mark = phase.mark { recover(mark) }
                return finish(frame)
            }
            return restoreFailed(frame)
        }
        guard succeeded, reply.consumed == true else {
            if case .key = kind {
                return (succeeded ? endBefore(unused: frame) : nil) ?? delegate(frame)
            }
            if case .commitRaw = kind { return switchMode(phase.mark == nil ? .direct : .halfASCII, frame) }
            return finish(frame)
        }
        facts.reply = reply
        if case .correct(let poll) = kind {
            facts.continuedList = continuingSuggestion(poll, reply, frame)
        }
        if let selected = facts.selected {
            guard reply.result?.text.isEmpty == false || reply.preedit?.text.isEmpty == false
            else { return finish(frame) }
            return compare(selected, frame)
        }
        if let url = reply.url, reply.deletion == nil {
            return external(.open(url), frame, then: .applyReply)
        }
        return apply(reply, frame)
    }

    func apply(_ reply: Reply, _ frame: InputContext) -> Step {
        let action = ReplyWrites(reply, replacing: phase.mark != nil && facts.typingTarget == nil)
        if let confirmed = reply.currentMode {
            mode = confirmed
            returnMode = reply.status?.activated == false ? nil : reply.status?.comebackMode
        }
        if let mark = heldMark, let step = applyHeld(action, mark, reply, frame) { return step }
        switch action {
        case .unresolved:
            if let mark = phase.mark { recover(mark) }
            return discardSession(frame)
        case .none: return present(frame)
        case .single(let writeAction):
            return write(writeAction, frame, then: .present)
        case .split(let first, let rest, let selection):
            // The remainder has no proven place once protection changed, so
            // nothing is split: commit all of it and reset the rest still held
            // by the session (#257). The reply's caret and Undo describe the
            // first part only, so the whole commit carries neither.
            guard facts.splitPath != .blocked else {
                facts.reply = nil
                return write(.commit(first + rest), frame, then: .reset)
            }
            // Before the first mark only the original caret is proven.
            // Keep the entire reply in the one write bound to that caret.
            if facts.initialCaret != nil {
                return hold(first, rest, selection, after: "", frame)
            }
            if case .editing(let mark) = phase,
               needsHeldPrefix(mark, reply: reply) {
                return hold(first, rest, selection, after: "", frame)
            }
            return beginSplit(first, rest, selection, reply, frame)
        }
    }

    // An immediate continuation cannot recover the clause if the caret
    // moves after the first write (#214, #348). Keep the edit together.
    // A zero length can also prevent proof of the prefix (#211).
    private func needsHeldPrefix(_ mark: Mark, reply: Reply) -> Bool {
        if reply.replayKeyAfterCommit == true { return holdsReplay(mark) }
        if TitiqSplitUsesImmediate(facts.splitPath) { return true }
        guard let range = mark.range else { return true }
        return (facts.documentLength ?? -1) < range.end
    }

    // The key's own new mark stays in one with the committed part where only
    // the caret is known, or where the field would place the rest after a
    // first part whose own place is not known (#435).
    private func holdsReplay(_ mark: Mark) -> Bool {
        !splitsUnnamed && (facts.splitPath == .caret || (mark.range == nil && facts.splitPath == .located))
    }

    // The field answers the document length 0 under the mark: whatever place
    // it reports, a key that commits this word and begins the next one writes
    // both without naming any (#435, #477). A clause committed inside the
    // same word (Ctrl+N) stays in one mark instead (needsHeldPrefix).
    var splitsUnnamed: Bool {
        phase.isEditing && facts.splitPath == .located && facts.documentLength == 0 && facts.report != nil
    }

    // A reply that continues an edit with a held prefix (#211). Nil when it
    // cannot be placed, to recover as any other reply.
    private func applyHeld(_ action: ReplyWrites, _ mark: Mark, _ reply: Reply,
                           _ frame: InputContext) -> Step? {
        switch action {
        case .single(let single):
            let (next, held) = holding(single)
            return write(next, frame, then: .present, held: held)
        case .split(let first, let rest, let selection):
            // A blocked split commits everything at once, as without
            // a held prefix (#257).
            guard facts.splitPath != .blocked else {
                facts.reply = nil
                return write(.commit(mark.heldText + first + rest), frame, then: .reset, held: mark.held)
            }
            if reply.replayKeyAfterCommit == true && !holdsReplay(mark) {
                return beginSplit(mark.heldText + first, rest, selection, reply, frame, held: mark.held)
            }
            return hold(first, rest, selection, after: mark.heldText, frame)
        case .none:
            return write(.commit(mark.heldText), frame, then: .present, held: mark.held)
        case .unresolved: return nil
        }
    }

    // The mark whose held prefix belongs to the edit a reply continues:
    // the same mark, not a new destination, a selection or a recovery (#211).
    var heldMark: Mark? {
        guard case .editing(let mark) = phase, mark.held > 0 else { return nil }
        return mark
    }

    // What a reply writes, with the held prefix ahead of it, and how many
    // units of it were committed before. Every route that writes a reply
    // goes through here (#211).
    func holding(_ action: WriteAction) -> (action: WriteAction, held: Int) {
        guard let mark = heldMark else { return (action, 0) }
        let shown = mark.heldText
        switch action {
        case .commit(let text): return (.commit(shown + text), mark.held)
        case .mark(let text, let selection):
            // A selection that cannot follow the held prefix commits it all.
            guard !text.isEmpty, let moved = Self.shift(selection, by: mark.held, in: shown + text) else {
                return (.commit(shown + text), mark.held)
            }
            return (.mark(shown + text, selection: moved), mark.held)
        }
    }

    // The length changed before a split (#348). Only the same edit can
    // hold the prefix. Recheck the original text, mark and selection at
    // the new write: an application edit may have changed all three.
    func holdSplit(_ plan: WritePlan, _ frame: InputContext) -> Step? {
        guard let suffix = plan.suffix, case .commit(let first) = plan.action,
              case .mark(let range) = plan.target, case .editing(var mark) = phase,
              mark.range == range, suffix.destination.edit == mark.version.edit else { return nil }
        mark.anchored = true
        reconciled(mark)
        return hold(first, suffix.text, suffix.selection, after: "", frame)
    }

    // Ctrl+N where the prefix cannot be placed: everything stays marked.
    private func hold(_ first: String, _ rest: String, _ selection: MarkedRange,
                      after shown: String, _ frame: InputContext) -> Step {
        let text = shown + first + rest
        let held = (shown + first).utf16.count
        guard let moved = Self.shift(selection, by: held, in: text) else {
            facts.reply = nil
            return write(.commit(text), frame, then: .reset, held: shown.utf16.count)
        }
        return write(.mark(text, selection: moved), frame, then: .present, held: held)
    }

    static func shift(_ selection: MarkedRange, by offset: Int, in text: String) -> MarkedRange? {
        MarkedRange(location: selection.location + offset, length: selection.length, in: text)
    }

    // swiftlint:disable:next cyclomatic_complexity - a closed list, each kind handed on (#360)
    func advance(_ frame: InputContext, _ next: FollowUp) -> Step {
        switch next {
        case .finish: return finish(frame)
        case .route: return route(frame)
        case .retryCharacter, .observeFreshKey: return observe(frame, then: next)
        case .delegateInitial, .delegateRemainder: return finish(frame)
        case .launchTool: return launchTool(frame)
        case .callback: return schedule(frame)
        case .applyReply:
            guard let reply = facts.reply else { return finish(frame) }
            return apply(reply, frame)
        case .afterMode: return afterMode(frame)
        case .present: return present(frame)
        case .schedule: return afterPresentation(frame)
        case .resume: return resume(frame)
        case .prepare: return prepare(frame)
        case .reset: return discardSession(frame, then: .present)
        case .restart: return discardSession(frame, then: .resume)
        }
    }
}

// The requests whose answer changes the mode or commits for the host
// (Core.modeAnswered): only these reach its commit (#360).
private enum ModeAnswer {
    case turnOn(InputMode)
    case mode(InputMode)
    case turnOff
    case submit
}
