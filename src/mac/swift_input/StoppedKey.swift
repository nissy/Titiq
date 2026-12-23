// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// At most one key is stopped for a mark, or for a split's rest, that could
// not be settled (#435). Nothing here decides where to write.
extension Core {
    func isLast(_ mark: Mark, _ frame: InputContext) -> Bool {
        mark.stopped && (frame.settlesMark || frame.switchesMode)
    }

    func isLastForRest(_ frame: InputContext) -> Bool { hasRemainder && phase.stopped && frame.settlesMark }

    // A key about to end consumed with the mark or the rest still open. The
    // first is recorded. The next one leaves the edit unwritten and then does
    // what it does without one; nil when the operation just ends.
    func leaveUnsettled(_ frame: InputContext) -> Step? {
        // The mode keys are not counted, but they too end what a stopped key
        // left before they switch.
        let switches = phase.stopped && frame.switchesMode
        guard active, switches || (frame.settlesMark && frame.disposition != .passThrough) else { return nil }
        switch phase {
        case .recovering(let mark):
            guard mark.stopped else {
                keyStopped()
                return nil
            }
            return leave(mark, frame)
        case .remainder(_, let wait):
            guard facts.resumedRemainder else { return nil }
            guard wait.stopped else {
                keyStopped()
                return nil
            }
            return discardRemainder(frame)
        case .idle, .editing, .away: return nil
        }
    }

    // The last key wrote the word, but the field does not show that the mark
    // ended. A key that only finishes the word did all it does.
    func leaveAttempted(_ outcome: WriteOutcome, _ frame: InputContext) -> Step? {
        guard outcome.attempted, !frame.goesOnAfterMark, case .recovering(let mark) = phase, isLast(mark, frame)
        else { return nil }
        markLeft(mark)
        return discardSession(frame)
    }

    private func leave(_ mark: Mark, _ frame: InputContext) -> Step {
        markLeft(mark)
        facts.typingTarget = nil
        facts.reply = nil
        guard facts.restoring else { return discardSession(frame, then: .resume) }
        // The connection failed for this key too: only a character is sent again.
        if frame.isTyping { return discardSession(frame, then: .retryCharacter) }
        frame.disposition = .passThrough
        return discardSession(frame)
    }

    // What the key that found the mark finished, or finished it, goes on to.
    func afterFinishedMark(_ frame: InputContext, inserted: Bool) -> FollowUp {
        if facts.restoring {
            // A completed mode request is not sent again. Only the new
            // character in the first failed key request can be retried.
            if inserted, let target = facts.modeTarget {
                mode = target
                returnMode = nil
            }
            return inserted && frame.isTyping ? .retryCharacter : .finish
        }
        switch frame.trigger {
        // The key that finished the mark did so and no more (#435): only
        // one that types, deletes or switches goes on after it.
        case .key where inserted && !frame.goesOnAfterMark: return .finish
        case .key, .modifier: return .resume
        case .mode: return .route
        case .activate, .deactivate, .submit, .reedit, .candidate, .callback, .cursor, .click,
             .toolResult, .registerWord: return .finish
        }
    }
}

extension InputContext {
    // Keys that finish or leave an open mark. The mode keys do so while they
    // switch, and a shortcut or a modifier alone goes to the application.
    var settlesMark: Bool {
        guard case .key(let key) = trigger else { return false }
        switch key {
        case .eisu, .kana, .unmapped: return false
        case .character, .space, .return, .delete, .escape, .other, .directCommand, .backslash, .shiftCharacter,
             .tab, .arrow: return true
        }
    }

    var switchesMode: Bool {
        if case .key(let key) = trigger { return key == .eisu || key == .kana }
        return false
    }

    var goesOnAfterMark: Bool { isTyping || !settlesMark || key == .backslash || key == .delete }
}

extension HostAdapter {
    // What recovery does with an interrupted mark, and at the last key for it.
    func recover(_ query: RecoveryQuery, client: AnyObject, current: () -> Bool) -> RecoveryResult {
        func valid() -> Bool { current() && protection == query.protection }
        let result = resolve(query, client: client, current: current)
        guard query.last, valid() else { return result }
        switch result {
        case .unresolved, .interrupted:
            return settleWhereWritten(query, client: client, current: valid) ?? result
        case .typing(let target):
            // Typing beside a visible mark first ends it over the text read
            // there (SplitTyping), which a field that answers none refuses.
            guard !EditProof.noMark(target.report),
                  let settled = settleWhereWritten(query, client: client, current: valid),
                  case .commit(_, _, let held?, _) = settled, held.withheld else { return result }
            return settled
        case .ended, .commit, .endProtected: return result
        }
    }

    // The last attempt (#435): Titiq's own spelling, only over the exact
    // range where it wrote the mark and the application still shows one, and
    // never over text it read as another. Anywhere else nothing is written:
    // a mark reported elsewhere may cover the user's other text.
    private func settleWhereWritten(_ query: RecoveryQuery, client: AnyObject, current: () -> Bool) -> RecoveryResult? {
        let old = query.mark
        let report = Self.mark(in: client)
        guard current() else { return nil }
        if EditProof.noMark(report) { return .ended(report) }
        guard query.protection == .normal, case .value(let shown) = report,
              shown.length == old.text.utf16.count else { return nil }
        // Its place was not kept (makeMark): only its length can agree.
        if old.unplaced == .once, old.protection == .normal {
            return .commit(old.text, replacing: nil, held: nil,
                           observed: .normal(mark: report, selection: .forbidden))
        }
        guard let range = old.range, shown == range else { return nil }
        let text = old.original?.text ?? old.text
        guard capabilities.contains(.selectedRange) else {
            return .commit(text, replacing: nil, held: nil, observed: .normal(mark: report, selection: .forbidden))
        }
        let selection = Self.selected(client)
        let read = Self.readText(client, range: range, text: old.text, knownLength: old.knownLength,
                                 stable: { current() && Self.selected(client) == selection && current() })
        guard current(), read != .contradicted, read.string.map({ $0.utf16.elementsEqual(old.text.utf16) }) ?? true
        else { return nil }
        let held = HeldText(range: range, text: old.text, knownLength: old.knownLength, withheld: read == .unreadable)
        return .commit(text, replacing: range, held: held, observed: .normal(mark: report, selection: selection))
    }
}

extension WritePlan {
    // Where the word that ended an interrupted mark by name stands.
    var finishedRange: DocumentRange? {
        guard case .finish = recovery, case .selection(let range) = target, case .commit(let text) = action
        else { return nil }
        return DocumentRange(location: range.location, length: text.utf16.count)
    }
}
