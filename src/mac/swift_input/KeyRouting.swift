// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

extension Core {
    func observe(_ frame: InputContext, then next: FollowUp = .finish) -> Step {
        awaitHost(.observation, frame, then: next, .observe(frame.token))
    }

    func check(_ proof: Proof, _ purpose: CheckPurpose, _ frame: InputContext) -> Step {
        awaitHost(.checking(purpose), frame, .check(frame.token, proof))
    }

    private func canReadContext(_ frame: InputContext) -> Bool {
        (phase.mark == nil || facts.typingTarget != nil) && facts.privacy == .normal
            && capabilities.contains([.selectedRange, .surroundingText])
    }

    func send(_ kind: Request.Kind, _ frame: InputContext, then next: FollowUp = .finish,
              approving original: Committed? = nil) -> Step {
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
        return self.request(request, frame, then: next, approving: original)
    }

    func route(_ frame: InputContext) -> Step {
        switch frame.trigger {
        case .activate, .click: return redisplay(frame)
        case .cursor: return finish(frame)
        case .registerWord: return registerWord(frame)
        case .toolResult(let reply):
            guard let result = reply.result else { return finish(frame) }
            // A tool's text did not come from the converter: the caret
            // leaves what Titiq committed, as with a key to the application.
            advanceContext(within: frame)
            facts.reply = reply
            let (action, held) = holding(.commit(result.text))
            return write(action, frame, then: .present, held: held)
        case .deactivate: return finish(frame)
        case .submit: return phase.mark == nil ? finish(frame) : send(.submit, frame)
        case .mode(let target): return switchMode(target, frame)
        case .reedit: return reedit(frame)
        case .candidate(let action): return send(.candidate(action), frame)
        case .callback(let correction):
            return dispatch(correction, frame)
        case .key(let key), .modifier(let key):
            switch key {
            case .unmapped: return delegate(frame)
            case .kana:
                tap(key, frame)
                return switchMode(.hiragana, frame)
            case .eisu:
                tap(key, frame)
                if facts.doubleTap { return send(.commitRaw, frame) }
                return switchMode(phase.mark == nil ? .direct : .halfASCII, frame)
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
    }

    func delegate(_ frame: InputContext) -> Step {
        if case .key = frame.trigger { advanceContext() }
        frame.disposition = .passThrough
        return finish(frame)
    }

    func received(_ response: ServerResponse, _ frame: InputContext, then next: FollowUp) -> Step {
        let (reply, kind) = (response.reply, response.kind)
        let succeeded = reply.sent && (reply.error == nil || reply.error == .success)
        switch kind {
        case .resetContext:
            // Client invalidates the replay log before contacting the server.
            // Even a failed reset must not skip the new field's policy.
            if !succeeded {
                switch next {
                case .prepare, .route, .observeFreshKey: break
                case .resume:
                    // EnsureCallCommand invalidates history even on failure.
                    // The unsent key still needs the host-side recovery proof.
                    guard case .recovering = phase else { return finish(frame) }
                case .finish, .retryCharacter, .afterMode, .present, .schedule, .reset,
                     .applyReply, .launchTool, .callback: return finish(frame)
                }
            }
            return advance(frame, next)
        case .testKey:
            // Only used without a composition. A missing context hint does
            // not determine whether the actual key was handled.
            if succeeded { facts.correctionLength = reply.live.precedingTextRequestLength ?? 0 }
            return send(.key, frame)
        case .prepareUndo: return preview(reply, frame)
        case .undo: return finish(frame) // Handled by the approval transition.
        case .turnOn(let target):
            return send(.mode(target), frame)
        case .mode(let target):
            if reply.error == .restoreFailed && phase.mark != nil { return restoreFailed(frame) }
            mode = target
            return showMode(frame)
        case .getStatus:
            if succeeded, let confirmed = reply.currentMode { mode = confirmed }
            return finish(frame)
        case .turnOff, .submit:
            if reply.error == .restoreFailed && phase.mark != nil { return restoreFailed(frame) }
            if case .turnOff = kind { mode = .direct }
            // A host commit cannot carry candidates or an undo target into
            // the field the application may be about to select.
            facts.reply = nil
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
        case .key, .toggleKana, .commitRaw, .correct, .callback, .candidate, .reconvert: break
        }

        if reply.error == .restoreFailed {
            if case .correct = kind {
                // Never finish the user's mark from a timer.
                if let mark = phase.mark { recover(mark) }
                return finish(frame)
            }
            return restoreFailed(frame)
        }
        guard succeeded, reply.consumed == true else {
            if case .key = kind { return delegate(frame) }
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
            return check(.selection(selected, facts.privacy), .afterSelection, frame)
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
        if let mark = heldMark {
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
                // A new key starts a new edit: this edit ends with its held
                // prefix, and the new one carries none.
                if reply.replayKeyAfterCommit == true {
                    return beginSplit(mark.heldText + first, rest, selection, reply, frame, held: mark.held)
                }
                return hold(first, rest, selection, after: mark.heldText, frame)
            case .none:
                return write(.commit(mark.heldText), frame, then: .present, held: mark.held)
            case .unresolved: break
            }
        }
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
            // A field that answers the length 0 cannot place the prefix
            // (#211): keep it marked instead of writing it.
            if case .editing(let mark) = phase, reply.replayKeyAfterCommit != true,
               let range = mark.range, facts.documentLength == 0, range.end > 0,
               WritePlan.needsLength(first, at: range, replacing: mark.text) {
                return hold(first, rest, selection, after: "", frame)
            }
            return beginSplit(first, rest, selection, reply, frame)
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

    func advance(_ frame: InputContext, _ next: FollowUp) -> Step {
        switch next {
        case .finish: return finish(frame)
        case .route: return route(frame)
        case .retryCharacter:
            return observe(frame, then: .retryCharacter)
        case .launchTool: return launchTool(frame)
        case .callback: return schedule(frame)
        case .applyReply:
            guard let reply = facts.reply else { return finish(frame) }
            return apply(reply, frame)
        case .afterMode:
            facts.modeTarget = nil
            if frame.key == .kana && facts.doubleTap && continues(frame) { return reedit(frame) }
            return finish(frame)
        case .present: return present(frame)
        case .schedule: return afterPresentation(frame)
        case .resume: return resume(frame)
        case .prepare: return prepare(frame)
        case .observeFreshKey:
            return observe(frame, then: .observeFreshKey)
        case .reset: return discardSession(frame)
        }
    }
}
