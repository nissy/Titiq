// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// Whether a key may reach the application while a mark is still recorded
// (#478). A key that may replace the mark is stopped only where the next one
// can still end the word by the place it has: stopping it anywhere else would
// lose the key and keep nothing. And how a mark ends in a field whose settings
// could not be read, as when the converter has ended: by the same looks and
// checks as anywhere, but with nothing asked of the converter.
extension Core {
    func route(_ frame: InputContext) -> Step {
        if holdsUnsent, unsent?.meetsKey == true { return routeUnsent(frame) }
        if settingsUnread { return routeUnread(frame) }
        return owesReset ? payReset(frame) : routeTrigger(frame)
    }

    // The mark could not be settled. False: the key is the application's.
    func stopsKey(for mark: Mark, _ frame: InputContext) -> Bool {
        guard frame.mayReplaceMark, facts.privacy == .normal, !mark.metProtection,
              capabilities.contains(.selectedRange), case .value(let shown)? = facts.report, shown.length > 0
        else { return false }
        // Where only its length can be compared the word is not written while
        // the settings are unread (RecoveryQuery.namedOnly).
        return mark.range != nil || (mark.unplaced == .once && !settingsUnread)
    }

    // A key that may replace a mark of no known place ends it first. Under
    // protection Tab leaves it as it is, as before (#401).
    func endsUnplaced(_ mark: Mark, _ frame: InputContext) -> Bool {
        mark.metProtection || facts.privacy == .protected ? frame.isReplacing : frame.mayReplaceMark
    }

    // The converter answered, but did not use a key that would replace the
    // word shown. That word ends first. One still being typed does so without
    // naming its place, which Chrome reports from a copy of the caret; one
    // the user left or clicked ends where it was just proven. A mark that
    // holds a committed part keeps the key instead (delegate).
    func endBefore(unused frame: InputContext) -> Step? {
        guard frame.mayReplaceMark, case .editing(let mark) = phase, mark.held == 0,
              facts.typingTarget == nil, !facts.restoring, facts.privacy == .normal, !mark.metProtection
        else { return nil }
        guard !mark.anchored else {
            recover(mark)
            return discardSession(frame, then: .resume)
        }
        return write(.commit(mark.text), frame, then: frame.goesOnAfterMark ? .restart : .reset)
    }

    // A key failed on its way, whatever the reason: the word it was typed over
    // ends once, as it is shown. The session may still have it, unless the
    // failure says that it was given up (restoreFailed): that is dropped
    // before anything else is sent (#478). A mark that holds a committed part
    // keeps the key instead (delegate).
    func endUnsent(_ frame: InputContext) -> Step? {
        guard case .key = frame.trigger, phase.mark != nil, heldMark == nil, !facts.restoring,
              facts.typingTarget == nil
        else { return nil }
        oweReset()
        return restoreFailed(frame)
    }

    // The same for one that was cancelled before it was sent.
    func endCancelled(_ call: Exchange) -> Step? {
        if case .retryCharacter = call.next { oweReset() }
        guard case .key = call.request.kind else { return nil }
        return endUnsent(call.context)
    }

    // Nothing proved that the mark can be finished: it stays recorded, and
    // Titiq writes no text for it.
    func unsettled(_ old: Mark, _ frame: InputContext, then next: FollowUp) -> Step {
        if facts.restoring {
            // Under protection no key is stopped (#401).
            if frame.key != nil, facts.privacy == .protected { return delegate(frame) }
            if old.anchored { return discardSession(frame) }
            return interruptRecovery(frame)
        }
        if mayHaveEnded(old) { return unsettledUnread(old, frame) }
        if stopsKey(for: old, frame) { return finish(frame) }
        // Do not let the native Return replace an unreadable mark
        // when the same key has already failed its original proof.
        if case .resume = next, old.unplaced == .never { return finish(frame) }
        return frame.key == nil ? finish(frame) : delegate(frame)
    }

    // A key in a field whose settings are unread, once its mark was looked
    // for. The word ends where it was proven; then the key does what it does
    // without one.
    func routeUnread(_ frame: InputContext) -> Step {
        guard frame.key != nil else { return finish(frame) }
        guard var mark = phase.mark else {
            // Executor holds the letter, or answers that nothing was sent.
            return frame.key?.isLetter == true && showsUnsent ? send(.key, frame) : delegate(frame)
        }
        mark.anchorUnsent()
        recover(mark)
        return discardSession(frame, then: .resume)
    }

    // What the field shows leaves nothing to end there. Nil goes on.
    func leaveUnread(_ reported: ObservedRange, _ frame: InputContext) -> Step? {
        guard settingsUnread, !holdsUnsent, frame.key != nil, let mark = phase.mark, !EditProof.noMark(reported)
        else { return nil }
        // As in Office, or where the report is hidden: whether the word is
        // still marked cannot be told.
        guard capabilities.contains(.selectedRange), case .value(let shown) = reported else {
            frame.disposition = .passThrough
            return finish(frame)
        }
        guard facts.protection == .normal, let caret = facts.selection else { return nil }
        // Away, the field showed the mark with no selection of its own: Claude
        // had finished the word.
        if mark.absence == .lost { return release(mark, frame) }
        // The user put the caret elsewhere: that is where the key works.
        // Chrome reports a new word at an old place, but shows the caret.
        if caret.isInside(shown) || mark.range.map(caret.isInside) ?? mark.holds(caret) == true { return nil }
        markLeft(mark)
        return discardSession(frame, then: .route)
    }

    // The user left the field with this mark, or clicked: the application may
    // have finished the word, and nothing is known of it since. A word typed
    // here since then only waits for the converter.
    func mayHaveEnded(_ mark: Mark) -> Bool { settingsUnread && mark.anchoring == .doubted }

    func unsettledUnread(_ mark: Mark, _ frame: InputContext) -> Step {
        stopsKey(for: mark, frame) ? finish(frame) : delegate(frame)
    }

    // A key overtaken while the settings are unread: the converter never had
    // it, and the word ends with the one after it, unless its mark stays.
    func goesOnOvertaken(_ frame: InputContext?) -> Bool {
        settingsUnread && frame?.disposition == nil && frame?.goesOnAfterMark == true
    }

    // The reset is owed instead of sent: what follows goes on as after one
    // that failed.
    func goOnUnsent(_ frame: InputContext, then next: FollowUp) -> Step {
        oweReset()
        return resetAnswered(false, frame, then: next)
    }

    // The converter still has what an unread field ended, and would go on
    // from it: that is dropped before anything else is asked.
    func payReset(_ frame: InputContext) -> Step {
        // An application that asks for the word gets it as it is shown.
        if case .submit = frame.trigger, phase.mark != nil { return restoreFailed(frame) }
        if var mark = phase.mark {
            mark.anchorUnsent()
            recover(mark)
        }
        return discardSession(frame, then: frame.key == nil ? .route : .resume)
    }
}

extension Event.Kind {
    // The Kana key without Command, in the field Titiq holds. Whatever became
    // of it, the application does not get it: Safari and TextEdit put U+0010
    // in the text (#478).
    @MainActor
    func keepsKana(in core: Core) -> Bool {
        guard case .input(let target, .key(.kana)) = self else { return false }
        return core.active && core.owner == target
    }
}

extension KeyKind {
    // Whether the application could type this key over a mark. Tab leaves
    // protected input alone (#401). This says nothing about conversion.
    enum MarkRisk: Sendable {
        case none, normalOnly, always

        func replaces(protected: Bool) -> Bool {
            self == .always || (self == .normalOnly && !protected)
        }
    }

    var markRisk: MarkRisk {
        switch self {
        case .character, .shiftCharacter, .backslash, .space, .return, .delete: .always
        case .tab: .normalOnly
        case .escape, .eisu, .kana, .other, .directCommand, .arrow, .unmapped: .none
        }
    }
}

extension InputContext {
    // A native edit carries no converter key, but its effect in the
    // application stays the same through a reset or a nested call.
    var markRisk: KeyKind.MarkRisk { (native ?? key)?.markRisk ?? .none }

    // The physical effect supplements conversion only when deciding
    // whether the application may handle this key.
    var delegationRisk: KeyKind.MarkRisk { press?.delegated.markRisk ?? markRisk }

    // Tab too is typed by a text view, though no conversion takes it.
    var mayReplaceMark: Bool { markRisk.replaces(protected: false) }
}

private extension DocumentRange {
    func isInside(_ other: DocumentRange) -> Bool { location >= other.location && end <= other.end }
}

extension Core {
    // What the mode is without a word.
    var restingMode: InputMode { returnMode ?? mode }

    // A word that ended without the converter leaves the mode as the converter
    // would: a temporary one goes back by itself, as there. Half-width Latin
    // is for a word, and without one it is direct input, which is owed.
    func endWordMode() {
        guard active, phase.isIdle else { return }
        if restingMode == .halfASCII { return switchUnasked(to: .direct) }
        guard restingMode != mode else { return }
        (mode, returnMode) = (restingMode, nil)
    }
}
