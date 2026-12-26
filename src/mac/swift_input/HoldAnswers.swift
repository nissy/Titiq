// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// The answers about letters held, in the converter's place.
extension Executor {
    // Nil: the converter is asked.
    func answerHeld(_ request: Request, _ sender: AnyObject, _ adapter: HostAdapter) -> Reply? {
        guard let hold = heldNow, hold.meetsKey else {
            // Nothing is sent in a field whose settings are unread.
            guard core.settingsUnread, case .key = request.kind else { return nil }
            return holdUnanswered(request, sender, adapter) ?? .unsent(.failure)
        }
        switch request.kind {
        case .key: return answerKey(hold, request, sender, adapter)
        case .submit: return commit(hold)
        case .correct: return look(hold, request, sender, adapter)
        default: return nil
        }
    }

    // A letter was sent and got no answer.
    func holdUnanswered(_ request: Request, _ sender: AnyObject, _ adapter: HostAdapter) -> Reply? {
        guard case .key = request.kind, let typing, typing.kind.isLetter, typing.isLetter, core.unsent == nil,
              core.showsUnsent, let hold = begin(typing) else { return nil }
        hold.context = request.context
        return first(hold, sender, adapter)
    }

    // They are to be shown with no mark there yet. A field that answers its
    // text without the mark may answer these very letters for it, but only if
    // the first of them stands after the caret now.
    private func first(_ hold: Hold<Host.Key>, _ sender: AnyObject, _ adapter: HostAdapter) -> Reply {
        let letter = String(hold.text.prefix(1))
        if (core.facts.documentLength ?? 0) == 0,
           core.facts.selection.map({ adapter.reads(letter, at: $0.end, sender) }) ?? true { hold.hidesMark = true }
        return .letters(hold)
    }

    private func answerKey(_ hold: Hold<Host.Key>, _ request: Request, _ sender: AnyObject,
                           _ adapter: HostAdapter) -> Reply? {
        if typing?.kind == .delete {
            hold.deleteLast()
            if hold.strokes.isEmpty { core.dropUnsent() }
            return core.phase.isIdle && !core.showsUnsent ? commit(hold) : .letters(hold)
        }
        guard typing?.isLetter == true || typing?.kind == .space else { return commit(hold) }
        hold.addTyping()
        if core.phase.isIdle {
            guard core.showsUnsent else {
                // Not here: the application types it, unless another followed.
                return hold.strokes.count > 1 ? commit(hold) : .unused
            }
            if hold.context == nil { hold.context = request.context }
            return first(hold, sender, adapter)
        }
        if let reply = replay(hold, request, sender, adapter, typed: true) { return reply }
        return core.phase.mark?.text == hold.text ? .waiting : .letters(hold)
    }

    private func commit(_ hold: Hold<Host.Key>) -> Reply {
        hold.show()
        return .commit(hold.text)
    }

    // Of the timer, which writes only where the mark reads as it was written.
    // Chrome goes on answering the place of a mark that the page removed, and
    // answers no text: there only a letter writes, as with any mark. One that
    // came in the middle of another event had no write of its own: this is it.
    private func look(_ hold: Hold<Host.Key>, _ request: Request, _ sender: AnyObject,
                      _ adapter: HostAdapter) -> Reply {
        guard let mark = core.phase.mark else {
            // Their first mark, or no field for one: there is none to look at.
            return core.showsUnsent ? first(hold, sender, adapter) : commit(hold)
        }
        let place = adapter.place(of: mark, mayHide: hold.hidesMark, client: sender) {
            self.goesOn(hold, request, sender)
        }
        guard place != .changed else { return changed() }
        if place == .unread { hold.hidesMark = true }
        if place.mayChange(typed: hold.hasUnseen),
           let reply = replay(hold, request, sender, adapter, typed: hold.hasUnseen) { return reply }
        guard core.unsent === hold else { return .waiting }
        // Only a letter goes on from here, however long that takes.
        if place == .unread, !hold.hasUnseen, converter().connect(), !hold.hasUnseen { return .ready }
        let writes = place.mayChange(typed: hold.hasUnseen) && mark.text != hold.text
        // Those not shown yet are shown first.
        if !writes, host.now() - hold.began >= MozcLink.limit(.start) || !host.mayAnswerLater { core.dropUnsent() }
        return writes ? .letters(hold) : .waiting
    }

    private func changed() -> Reply {
        core.dropUnsent()
        return .unsent(.restoreFailed)
    }

    private func goesOn(_ hold: Hold<Host.Key>, _ request: Request, _ sender: AnyObject) -> Bool {
        core.isCurrent(request.token) && client === sender && heldNow === hold
    }

    // They stay as they are shown, for the next key to end.
    private func giveUp(_ hold: Hold<Host.Key>) -> Reply {
        core.dropUnsent()
        return core.phase.mark?.text == hold.text ? .waiting : .letters(hold)
    }

    // All of them, from the first or from where the last look left off. Nil:
    // not now.
    private func replay(_ hold: Hold<Host.Key>, _ request: Request, _ sender: AnyObject, _ adapter: HostAdapter,
                        typed: Bool) -> Reply? {
        func valid() -> Bool { goesOn(hold, request, sender) }
        guard let mark = core.phase.mark else { return nil }
        // Before anything is sent, and again before it is written.
        func stands() -> HostAdapter.HeldPlace {
            adapter.place(of: mark, mayHide: hold.hidesMark, client: sender, current: valid)
        }
        let before = stands()
        guard before.mayChange(typed: typed) else { return before == .changed ? changed() : nil }
        guard valid(), converter().connect(), readSettings(hold) else { return nil }
        guard !hold.endsInside(core.settings) else { return giveUp(hold) }
        guard send(hold, request, adapter, valid) else { return core.unsent === hold ? nil : giveUp(hold) }
        let after = stands()
        guard after.mayChange(typed: typed) else { return after == .changed ? changed() : nil }
        guard valid(), hold.isAnswered, var reply = hold.answer else { return nil }
        reply.unsent = .converted
        hold.offered = true
        return reply
    }

    private func readSettings(_ hold: Hold<Host.Key>) -> Bool {
        guard core.settingsUnread else { return true }
        guard let settings = converter().readSettings(capabilities: core.capabilities, mode: core.mode)
        else { return false }
        core.settingsRead(settings)
        hold.remap(host.remap)
        return true
    }

    // False: not all are sent, or one of them did what cannot be shown here.
    private func send(_ hold: Hold<Host.Key>, _ request: Request, _ adapter: HostAdapter,
                      _ valid: () -> Bool) -> Bool {
        let start = host.now()
        func tell(_ kind: Request.Kind, _ key: Host.Key?, _ text: RequestContext.Text) -> Reply? {
            let settings = core.settings
            let context = RequestContext(settings: InputSettings(mode: core.mode,
                                                                 liveConversion: settings.liveConversion,
                                                                 correctionContext: settings.correctionContext,
                                                                 yenAsBackslash: settings.yenAsBackslash),
                                         capabilities: core.capabilities, text: text, privateInput: nil)
            return ask(Request(token: request.token, id: RequestID(core.number()), kind: kind,
                               revision: request.revision, context: context,
                               immediateLiveConversion: request.immediateLiveConversion), key)
        }
        let plain = RequestContext.Text.normal(preceding: nil, correctionPreceding: nil)
        core.oweReset()
        if hold.sent == 0, tell(.resetContext, nil, plain)?.succeeded != true { return false }
        while !hold.isAnswered {
            guard valid(), adapter.protection == .normal, host.now() - start <= MozcLink.limit(.brief)
            else { return false }
            let text = hold.sent == 0 ? hold.context?.text ?? plain : plain
            guard let reply = tell(.key, hold.next.key, text), reply.succeeded,
                  hold.answer.map({ $0.sessionID == reply.sessionID }) ?? true else {
                hold.restart()
                return false
            }
            guard reply.onlyComposes else {
                _ = tell(.resetContext, nil, plain)
                core.dropUnsent()
                return false
            }
            hold.answered(reply)
        }
        return true
    }
}

private extension Reply {
    var onlyComposes: Bool {
        consumed == true && result?.text.isEmpty != false && deletion == nil && url == nil && launchTool == nil
            && preedit?.text.isEmpty == false
    }

    init(consumed: Bool?, error: Error? = nil, result: Commit? = nil, preedit: Preedit? = nil) {
        self.init(sent: error == nil, sessionID: nil, error: error, consumed: consumed, privateInput: nil, mode: nil,
                  status: nil, result: result, preedit: preedit, deletion: nil, candidates: nil, callback: nil,
                  live: Live(conversion: nil, pending: nil, reading: nil, correctionPending: nil,
                             precedingTextRequestLength: nil), replayKeyAfterCommit: nil)
    }

    static var unused: Reply { Reply(consumed: false) }
    static func unsent(_ error: Error) -> Reply { Reply(consumed: nil, error: error) }
    static func commit(_ text: String) -> Reply {
        Reply(consumed: true, result: Commit(text: text, key: nil, cursorOffset: 0, undoID: nil))
    }

    static var ready: Reply {
        var reply = Reply(consumed: true)
        reply.unsent = .ready
        return reply
    }

    static var waiting: Reply {
        var reply = Reply(consumed: true)
        reply.unsent = .waiting
        return reply
    }

    @MainActor
    static func letters<Key>(_ hold: Hold<Key>) -> Reply {
        hold.show()
        let text = hold.text, count = UInt32(text.unicodeScalars.count)
        let segment = Segment(highlighted: false, value: text, scalarCount: count, key: nil, pendingRoman: nil,
                              correctedReading: nil)
        var reply = Reply(consumed: true, preedit: text.isEmpty ? nil : Preedit(
            cursor: count, highlightedPosition: nil, toggleable: nil, segments: [segment]))
        reply.unsent = .letters(hold.id)
        return reply
    }
}

extension HostAdapter {
    enum HeldPlace {
        // As written, read back, and the same without its text.
        case same, unread
        // The application still answers what was before the last write.
        case later
        case changed

        // typed: a letter is to be shown. Without one the timer goes by the
        // text alone (look).
        func mayChange(typed: Bool) -> Bool { self == .same || (typed && self == .unread) }
    }

    func reads(_ text: String, at location: Int, _ client: AnyObject) -> Bool {
        func normal() -> Bool { protection == .normal }
        guard capabilities.contains(.surroundingText), normal(),
              let range = DocumentRange(location: location, length: text.utf16.count) else { return false }
        return Self.readText(client, range: range, stable: normal).string == text
    }

    // Whether the mark of the letters is still the one written. mayHide: what
    // reads as they do may stand after them, where the length is hidden.
    func place(of mark: Mark, mayHide: Bool, client: AnyObject, current: () -> Bool) -> HeldPlace {
        func valid() -> Bool { current() && protection == .normal }
        guard valid() else { return .later }
        // Nothing such a field reports is compared. Core goes on with the mark
        // as it does with any (MarkPlace).
        if mark.place.isUnreliable { return .unread }
        let answer = Self.mark(in: client)
        guard valid() else { return .later }
        guard let range = mark.range, case .value(let report) = answer else { return .changed }
        guard report == range else {
            let lags = report.location == range.location && mark.continuation.previousLengths.contains(report.length)
            return lags ? .later : .changed
        }
        guard Self.selected(client) == mark.expectedSelection.map(ObservedRange.value), valid() else { return .later }
        guard capabilities.contains(.surroundingText) else { return .unread }
        let read = Self.readMark(client, range: range, text: mark.text, stable: valid)
        if read == .unreadable { return valid() ? .unread : .later }
        guard let text = read.string, text.utf16.elementsEqual(mark.text.utf16) else { return .changed }
        return mayHide && Self.hidesLength(client) ? .unread : .same
    }
}
