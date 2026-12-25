// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// What an event may wait for, and the settings it needs first (#478).
extension Executor {
    // A key, as the host maps it. Where the settings are unread the converter
    // is asked for them first, and the key is mapped again with what it says:
    // Kana input and the Yen key hold from the first press (#478).
    func press(_ owner: Owner, _ sender: AnyObject, time: UInt64? = nil, literal: String? = nil,
               _ map: () -> (kind: KeyKind, key: Host.Key?)) -> Disposition? {
        let outermost = budget == nil
        defer { if outermost { answeredAt = host.now() } }
        var mapped = map()
        let age = age(of: time)
        return within(.input(owner, .key(mapped.kind)), age: age) {
            if readSettings(for: mapped.kind, owner, sender) { mapped = map() }
            switch typed(mapped.kind, literal, age: age, sender) {
            case .inPlace: mapped = (.unmapped, nil)
            // The mark goes on as it was.
            case .beforeMark: return .consumed
            case nil: break
            }
            let answer = perform(.input(owner, .key(mapped.kind)), sender, key: mapped.key, time: time,
                                 literal: literal)
            if answer == .consumed, client === sender, host.holds(sender) { host.setLayout(client: sender) }
            return answer
        }
    }

    // How long ago the key was sent: after it was pressed, and after the one
    // before it was answered. One without a time was sent now.
    private func age(of time: UInt64?) -> UInt64 {
        guard let time, time > 0 else { return 0 }
        let (now, sent) = (host.now(), max(time, answeredAt))
        return now > sent ? now - sent : 0
    }

    // The application may have typed a key itself that comes so late. The time
    // alone does not tell: a key can also wait for an application that was
    // busy.
    private func typed(_ key: KeyKind, _ literal: String?, age: UInt64, _ sender: AnyObject) -> HostAdapter.Typed? {
        guard age > WaitPolicy.writeLimit(marked: false), key.isLetter || key == .space, client === sender,
              let literal, !literal.isEmpty else { return nil }
        let adapter = HostAdapter(capabilities: core.capabilities, secureInput: host.secureInput)
        guard let mark = core.phase.mark else { return adapter.follows(literal, sender) ? .inPlace : nil }
        return adapter.typed(literal, over: mark, sender)
    }

    func within<T>(_ event: Event.Kind, age: UInt64 = 0, _ body: () -> T) -> T {
        let policy = WaitPolicy(event, marked: core.phase.mark != nil, held: core.holdsUnsent)
        let came = host.now()
        defer { WaitPolicy.Budget.ended(from: came, at: host.now()) }
        return WaitPolicy.Budget.within(policy, from: host.converterTime(), at: host.now(), age: age) {
            let before = budget
            budget = $0
            defer { budget = before }
            return body()
        }
    }

    // A word that an earlier key left to be ended is read again right before
    // it is written, so that key never comes too late.
    func isLate(_ plan: WritePlan) -> Bool {
        if isOutdated {
            core.facts.late = true
            return true
        }
        if case .commit = plan.action, plan.recovery != nil { return false }
        guard budget?.isLate(at: host.now(), marked: core.phase.mark != nil) == true else { return false }
        core.facts.late = true
        return true
    }

    // Whoever calls the converter does it through here.
    func converter(protected: Bool = false) -> Host {
        if let budget { host.allow(budget.patience(protected: protected)) }
        return host
    }

    // Only between operations. Nothing of the field is read or asked.
    private func readSettings(for key: KeyKind, _ owner: Owner, _ sender: AnyObject) -> Bool {
        guard waiting == nil, client === sender, core.readsSettings(for: key, owner),
              let settings = converter(protected: host.secureInput())
                  .readSettings(capabilities: core.capabilities, mode: core.mode),
              client === sender, core.readsSettings(for: key, owner) else { return false }
        core.settingsRead(settings)
        return true
    }
}

extension KeyKind {
    // Typed as text by an application that takes it.
    var isLetter: Bool {
        switch self {
        case .character, .shiftCharacter, .backslash: true
        case .space, .return, .delete, .escape, .tab, .arrow, .other, .directCommand, .unmapped, .kana, .eisu: false
        }
    }
}

extension HostAdapter {
    enum Typed { case inPlace, beforeMark }

    // TextEdit types it over the mark, and Chrome before it: there the caret
    // moves, and the place the mark is reported at does not.
    func typed(_ text: String, over mark: Mark, _ client: AnyObject) -> Typed? {
        guard capabilities.contains(.selectedRange), protection == .normal else { return nil }
        let report = Self.mark(in: client)
        if EditProof.noMark(report) { return follows(text, client) ? .inPlace : nil }
        guard let drift = mark.drift, case .value(let caret) = Self.selected(client), protection == .normal,
              mark.drift(report, caret) == drift + text.utf16.count else { return nil }
        return .beforeMark
    }

    // Whether the caret stands right after this text.
    func follows(_ text: String, _ client: AnyObject) -> Bool {
        func normal() -> Bool { protection == .normal }
        guard capabilities.contains([.selectedRange, .surroundingText]), normal(),
              case .value(let caret) = Self.selected(client), caret.length == 0,
              let range = DocumentRange(location: caret.location - text.utf16.count, length: text.utf16.count)
        else { return false }
        return Self.readText(client, range: range, stable: normal).string == text
    }
}

extension Core {
    // A write that would come after the application acted on the key itself
    // was not begun. With no mark the application types the key, or did (#478).
    // A mark is read again before the next key ends it, and the converter
    // forgets it: the application may have written over it. Letters held are
    // kept, and written the next time.
    func lateWrite(_ frame: InputContext) -> Step {
        if holdsUnsent, let unsent {
            guard phase.isIdle, frame.key?.isLetter == true, unsent.beginsWithKey else { return scheduleUnsent(frame) }
            frame.disposition = .passThrough
            return finish(frame)
        }
        dropUnsent()
        guard let mark = phase.mark else {
            if frame.key?.isLetter == true { frame.disposition = .passThrough }
            return discardSession(frame)
        }
        return interruptContinuation(mark, frame)
    }
}
