// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// What a test does with a CoreRig: deliver an event, type a key or ask Core
// alone. A key Core leaves to the application is applied to the field.
extension CoreRig {
    func notify(_ event: Event.Kind, reply: Reply? = nil, then second: Reply? = nil) throws {
        guard try drive(event, reply: reply, then: second) == nil else { throw Failure.extraKeyAnswer }
    }

    @discardableResult
    func key(_ key: KeyKind, _ reply: Reply? = nil, then second: Reply? = nil,
             third: Reply? = nil, character: String = "a") throws -> Disposition {
        try dispatch(key, character: character, reply: reply, then: second, third: third)
    }

    @discardableResult
    func press(_ input: FakeSession.Input, character: String = "a") throws -> Disposition {
        let key: KeyKind
        switch input {
        case .text: key = .character
        case .enter: key = .return
        case .escape: key = .escape
        case .delete: key = .delete
        case .modifier: key = .other
        case .kana: key = .kana
        }
        return try dispatch(key, character: character, input: input)
    }

    private func dispatch(_ key: KeyKind, character: String, reply: Reply? = nil,
                          then second: Reply? = nil, third: Reply? = nil,
                          input: FakeSession.Input? = nil) throws -> Disposition {
        let event: Event.Kind
        if case .modifier? = input { event = .modifier(owner, key) } else { event = .key(owner, key) }
        let target = document
        guard let answer = try drive(event, reply: reply, then: second, third: third, input: input, literal: character)
        else { throw Failure.noKeyAnswer }
        if answer == .passThrough {
            log.append(.delegate)
            if case .modifier? = input { return answer }
            try target.delegated(key, character: character)
        }
        return answer
    }

    // A stale replacement can survive a correct-looking rollback (#226).
    func expectNextCommitAtEnd(_ text: String) throws {
        try #require(document.text == text && document.mark == nil)
        let end = text.utf16.count
        document.selection = end..<end
        try key(.character, scriptedReply(commit: "う"))
        #expect(document.text == text + "う" && document.mark == nil)
    }

    func undoLastCommit() throws {
        guard try drive(.reedit(owner), reply: nil, then: nil, input: .kana) == nil else {
            throw Failure.extraKeyAnswer
        }
    }

    // Core alone, for a test that delivers each result itself.
    func step(_ kind: Event.Kind) -> Step {
        clock += 1
        return core.reduce(Event(uptimeNanoseconds: clock, kind: kind))
    }
}

// The host's part that needs nothing of the call under way.
extension CoreRig {
    func allow(_ patience: Patience) { ended?.allow(patience) }
    func converterTime() -> UInt64 { ended?.time() ?? 0 }

    func readSettings(capabilities: FieldCapabilities, mode: InputMode) -> InputSettings? {
        ended?.readsSettings() ?? true ? preparedSettings : nil
    }

    func connect() -> Bool { ended?.connect() ?? true }
    var mayAnswerLater: Bool { ended?.mayAnswerLater ?? false }
    func heldEditShown() { ended?.heldEdits += 1 }
    func letters(_ key: FakeSession.Input?, _ literal: String?) -> String? {
        literal.map { shows?($0) ?? $0 }
    }
    func remap(_ key: FakeSession.Input) -> FakeSession.Input { key }
    func setLayout(client: AnyObject) { layouts += 1 }
    func prepareConverter() -> Bool { true }
    func open(_ url: String, from client: AnyObject, current: () -> Bool) {}

    func launch(_ tool: Reply.Tool, selection: String?) {
        launches.append(Launch(tool: tool, selection: selection))
    }

    func openEmptyWordRegister() {
        if let tool = ExternalAction.emptyWordRegister {
            launches.append(Launch(tool: tool.tool, selection: tool.selection))
        }
    }

    func now() -> UInt64 {
        clock += 1
        return clock
    }
}

extension Trigger {
    var key: KeyKind? { if case .key(let key) = self { key } else { nil } }
}

extension Executor {
    // As InputDriver does: a key goes in by press, any other event by run.
    func deliver(_ event: Event.Kind, _ sender: AnyObject, key: Host.Key? = nil,
                 literal: String? = nil, time: UInt64? = nil) -> Disposition? {
        guard case .input(let owner, .key(let kind)) = event else {
            return run(event, sender, key: key, literal: literal)
        }
        return press(owner, sender, time: time, literal: literal) { (kind, key) }
    }
}

// What OwnershipTests set and observe on a rig as a holder.
@MainActor
final class Holding {
    // Fields a test let go, as if their objects went away.
    var goneFields: Set<FieldID> = []
    // For Ownership, as InputDriver's.
    var switching: UInt64 = 0
    // Runs once inside the next stop of the timer: as a hold ends, before
    // Core hears of it, an IMK call nested in the leaving.
    var duringStop: ((CoreRig) -> Void)?
    // Runs once inside the next deactivation's run, after Core decided it:
    // an IMK call nested in the leaving, as a write can cause.
    var duringDeactivate: ((CoreRig) -> Void)?
    // Runs once inside the next call that shows a mode, after the host took it.
    var duringModeDisplay: ((CoreRig) -> Void)?
    fileprivate(set) var lostClaims = 0
    // Fields left with their display taken down (OwnershipHolder.didLeave).
    fileprivate(set) var leaves = 0

    func nest(_ hook: ReferenceWritableKeyPath<Holding, ((CoreRig) -> Void)?>, _ rig: CoreRig) {
        let nested = self[keyPath: hook]
        self[keyPath: hook] = nil
        nested?(rig)
    }
}

// The tests' holder: Ownership ends it through the same executor entries
// as InputDriver.
extension CoreRig: OwnershipHolder {
    var switching: UInt64 {
        get { holding.switching }
        set { holding.switching = newValue }
    }
    func didLoseClaim() { holding.lostClaims += 1 }
    func didLeave(_ field: AnyObject) { holding.leaves += 1 }

    // The executor entry Ownership takes for a field still there (#353).
    func deactivate() throws {
        display.closePage()
        try scripted([]) { executor.deactivate(client(document), retaken: { false }) }
    }

    // Preserve the identity of each field across A → B → A. A repeated
    // activation can be ignored by Core while the field is being prepared.
    func activate(_ target: FakeDocument, deactivateFirst: Bool = true) throws {
        if deactivateFirst && document !== target && core.active { try deactivate() }
        if !fields.contains(where: { $0 === target }) { fields.append(target) }
        let index = try #require(fields.firstIndex { $0 === target })
        activation += 1
        document = target
        owner = Owner(controller: owner.controller, field: FieldID(UInt64(index + 1)),
                      activation: ActivationID(activation))
        try notify(.activate(owner, live: liveFields))
        if let current = core.owner { owner = current }
    }

    // The fields this rig has activated, less those a test let go (field
    // IDs are positions in `fields`, from 1).
    var liveFields: Set<FieldID> {
        Set(fields.indices.map { FieldID(UInt64($0 + 1)) }).subtracting(holding.goneFields)
    }
}
