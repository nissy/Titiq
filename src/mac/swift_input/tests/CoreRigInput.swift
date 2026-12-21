// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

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
