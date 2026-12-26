// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// What an event may wait for, and the settings it needs first (#478).
extension Executor {
    private struct MappedPress {
        let kind: KeyKind
        let key: Host.Key?
        let delegated: KeyKind
    }

    // Check each mapping before testing a late key or queueing it.
    private func admitted(_ mapped: (kind: KeyKind, key: Host.Key?), _ owner: Owner,
                          _ physical: KeyKind.Physical?) -> MappedPress? {
        let delegated = mapped.kind.delegatedKind(physical)
        guard !core.keepsHeldKey(owner, risk: delegated.markRisk, unmapped: mapped.kind == .unmapped)
        else { return nil }
        return MappedPress(kind: mapped.kind, key: mapped.key, delegated: delegated)
    }

    // A key, as the host maps it. Where the settings are unread the converter
    // is asked for them first, and the key is mapped again with what it says:
    // Kana input and the Yen key hold from the first press (#478).
    func press(_ owner: Owner, _ sender: AnyObject, time: UInt64? = nil, literal: String? = nil,
               physical: KeyKind.Physical? = nil,
               _ map: () -> (kind: KeyKind, key: Host.Key?)) -> Disposition? {
        let outermost = budget == nil
        guard var mapped = admitted(map(), owner, physical) else { return .consumed }
        let age = age(of: time), came = host.now()
        defer { recordAnswer(outermost: outermost, age: age, arrived: came) }
        return within(.input(owner, .key(mapped.kind)), age: age) {
            if readSettings(for: mapped.kind, owner, sender) {
                guard let updated = admitted(map(), owner, physical) else { return .consumed }
                mapped = updated
            }
            if let native = nativeEdit(owner, mapped.kind, physical, age: age) {
                return perform(.input(owner, .native(native)), sender, key: nil, time: time, literal: nil)
            }
            return dispatchKey(mapped, owner, sender, literal, timing: (time, age))
        }
    }

    private func dispatchKey(_ press: MappedPress, _ owner: Owner, _ sender: AnyObject,
                             _ literal: String?, timing: (time: UInt64?, age: UInt64)) -> Disposition? {
        var mapped = press
        switch typed(mapped.kind, literal, age: timing.age, sender) {
        case .withoutMark:
            // Letters not shown yet stay, for the timer.
            if core.unsent?.hasUnseen == true { return .passThrough }
            mapped = MappedPress(kind: .unmapped, key: nil, delegated: .unmapped)
        // The mark goes on as it was.
        case .beforeMark(let count):
            core.changeMark {
                $0.drift? += count
                $0.noteMoved(by: count)
            }
            return .consumed
        case .unclear: guard core.doubtMark() else { return .consumed }
        case nil: break
        }
        let answer = perform(.input(owner, .key(mapped.kind)), sender, key: mapped.key, time: timing.time,
                             literal: literal, delegated: mapped.delegated)
        if answer == .consumed, client === sender, host.holds(sender) { host.setLayout(client: sender) }
        return answer
    }

    // While the split's word may still stand, even an overdue letter
    // belongs only to the application. Never replay it through conversion.
    private func nativeEdit(_ owner: Owner, _ key: KeyKind, _ physical: KeyKind.Physical?, age: UInt64) -> KeyKind? {
        guard core.active, core.owner == owner, core.phase.refusedMark != nil else { return nil }
        switch key {
        // Conversion may know the key without naming its native effect
        // (keypad digits, for example). Never interpret a mode or navigation key.
        case .other, .unmapped, .directCommand: return physical?.kind
        case .character, .shiftCharacter, .backslash, .space:
            return age > WaitPolicy.writeLimit(marked: false) ? key : nil
        case .return, .delete, .tab, .escape, .kana, .eisu, .arrow: return nil
        }
    }

    private func recordAnswer(outermost: Bool, age: UInt64, arrived: UInt64) {
        if outermost { answeredAt = host.now() }
        // A key late on arrival was already checked by typed.
        let limit = WaitPolicy.writeLimit(marked: false)
        if (age > limit ? 0 : age) + host.now() - arrived > limit { core.mayHaveTyped() }
    }

    // How long this input method kept the key waiting since it was pressed,
    // and since the one before it was answered. An old key alone does not
    // tell: it can have waited for an application that was busy.
    private func age(of time: UInt64?) -> UInt64 {
        guard let time, time > 0 else { return 0 }
        return WaitPolicy.Budget.blocked(since: max(time, answeredAt), until: host.now())
    }

    // The application may have typed a key itself that comes so late.
    private func typed(_ key: KeyKind, _ literal: String?, age: UInt64, _ sender: AnyObject) -> HostAdapter.Typed? {
        let adapter = HostAdapter(capabilities: core.capabilities, secureInput: host.secureInput)
        if client === sender, let mark = core.doubtedMark, !adapter.typedOver(mark, sender) { core.trustMark() }
        guard age > WaitPolicy.writeLimit(marked: false), key.isLetter || key == .space, client === sender,
              let literal, !literal.isEmpty else { return nil }
        return adapter.typed(literal, over: core.phase.mark, sender)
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
    // Conversion may call a printable keypad digit "other". Keep its
    // conversion role and carry its native effect only for delegation.
    fileprivate func delegatedKind(_ physical: Physical?) -> KeyKind {
        guard let physical else { return self }
        switch self {
        case .other, .directCommand: return physical.kind
        case .unmapped: return physical.emptyRisk == .none ? self : physical.kind
        default: return self
        }
    }

    // Typed as text by an application that takes it.
    var isLetter: Bool {
        switch self {
        case .character, .shiftCharacter, .backslash: true
        case .space, .return, .delete, .escape, .tab, .arrow, .other, .directCommand, .unmapped, .kana, .eisu: false
        }
    }
}

// Whether the application typed a key itself before Titiq had it. The one
// place that tells, by what TextEdit and Chrome were measured to answer.
extension HostAdapter {
    enum Typed {
        // With no mark it did, or that cannot be told. Given the key, it types
        // it only if it did not.
        case withoutMark
        // Chrome types before the mark, which stays.
        case beforeMark(Int)
        // TextEdit types over the mark and goes on reporting it.
        case unclear
    }

    // Nil: it did not.
    func typed(_ text: String, over mark: Mark?, _ client: AnyObject) -> Typed? {
        func normal() -> Bool { protection == .normal }
        let readsCaret = capabilities.contains(.selectedRange) && normal()
        guard let mark, case let report = Self.mark(in: client), !EditProof.noMark(report) else {
            return readsCaret ? typed(text, client, normal) : .withoutMark
        }
        guard readsCaret, normal(), case .value(let span) = report,
              case .value(let caret) = Self.selected(client), normal() else { return .unclear }
        let read = capabilities.contains(.surroundingText)
            ? Self.readMark(client, range: span, text: mark.text, stable: normal).string : nil
        if let read {
            // Over a mark that begins with the same letter it may read the same.
            let stands = read == mark.text && (!read.hasPrefix(text)
                || (read != text && mark.agrees(span, selection: caret)))
            return stands ? nil : .unclear
        }
        guard let before = mark.drift, let drift = mark.drift(report, caret) else { return .unclear }
        return drift == before ? nil : drift == before + text.utf16.count ? .beforeMark(text.utf16.count) : .unclear
    }

    // The key before took too long, and wrote nothing that would tell. Only a
    // field that speaks of its whole text does.
    func typedOver(_ mark: Mark, _ client: AnyObject) -> Bool {
        func normal() -> Bool { protection == .normal }
        guard capabilities.contains([.selectedRange, .surroundingText]), normal(),
              case let report = Self.mark(in: client), !EditProof.noMark(report),
              case .value(let span) = report, normal(),
              case .value(1...) = documentLength(client, current: normal) else { return false }
        return Self.readText(client, range: span, stable: normal).string != mark.text
    }

    private func typed(_ text: String, _ client: AnyObject, _ normal: () -> Bool) -> Typed? {
        guard capabilities.contains(.surroundingText), case .value(let caret) = Self.selected(client), normal()
        else { return .withoutMark }
        guard caret.length == 0 else { return nil }
        guard let range = DocumentRange(location: caret.location - text.utf16.count, length: text.utf16.count) else {
            // Chrome answers 0 until its caret moved.
            if case .value(1...) = documentLength(client, current: normal) { return nil }
            return .withoutMark
        }
        guard let read = Self.readText(client, range: range, stable: normal).string else { return .withoutMark }
        return read == text ? .withoutMark : nil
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
        doubtMark()
        return interruptContinuation(phase.mark ?? mark, frame)
    }

    // A key took so long that the application may have typed it.
    func mayHaveTyped() {
        changeMark { ($0.drift, $0.overtyped) = (nil, max(1, $0.overtyped)) }
    }

    // The mark goes on, but for a key that took so long.
    var doubtedMark: Mark? {
        guard currentTrigger == nil, case .editing(let mark) = phase, mark.overtyped > 0 else { return nil }
        return mark
    }

    func doubted(by frame: InputContext) -> Mark? {
        guard case .key = frame.trigger, case .editing(let mark) = phase, mark.overtyped > 0 else { return nil }
        return mark
    }

    // Not typed over: but it may have been typed before the mark.
    func trustMark() {
        changeMark {
            $0.noteMoved(by: $0.overtyped)
            $0.overtyped = 0
        }
    }

    // The application may have typed a key over the mark. The key that finds
    // out ends there: nothing of it is written or sent, and the next one ends
    // the mark. False: that is under way already.
    @discardableResult
    func doubtMark() -> Bool {
        loseShown()
        changeMark { ($0.overtyped, $0.unsent) = ($0.overtyped + 1, nil) }
        guard currentTrigger == nil, case .editing = phase else { return false }
        return true
    }
}
