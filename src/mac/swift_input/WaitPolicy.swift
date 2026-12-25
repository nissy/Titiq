// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// What a call to the converter may do about one that has ended or does not
// answer (#478).
struct Patience: Equatable, Sendable {
    enum Answer: CaseIterable, Sendable {
        case wait   // Request a start, and wait for it.
        case ask    // Request a start, and go on without it.
        case leave  // Send only if the converter runs.
    }
    let answer: Answer
    // For all that the event asks, by the clock that runs only while the
    // converter is started, waited for or asked: a slow application takes
    // none of it (Host.converterTime).
    let deadline: UInt64
    // Less than the event's own time, for what it interrupted had no more.
    let cutShort: Bool
    // A key the converter converts, typed by the user.
    let typed: Bool
    // Whether a lost session may be made again.
    let newSession: Bool
}

// The one place that decides it, from the event, the mark recorded when it
// came and protection.
struct WaitPolicy {
    let answer: Patience.Answer
    private let protected: Patience.Answer
    private let typed: Bool
    private let newSession: Bool

    init(_ event: Event.Kind, marked: Bool) {
        var (answer, protected) = (Patience.Answer.leave, Patience.Answer.leave)
        var (typed, newSession) = (false, true)
        switch event {
        case .input(_, .key(let key)):
            switch key {
            // They only switch, whatever the converter does.
            case .kana, .eisu: break
            case .unmapped: break
            case .character, .shiftCharacter, .backslash: (answer, protected, typed) = (.wait, .ask, true)
            // The application takes them where there is nothing to convert.
            case .space, .return, .delete, .escape, .tab, .arrow, .other, .directCommand:
                (answer, protected, typed) = (marked ? .wait : .ask, .ask, true)
            }
        case .addressed(_, .candidate): answer = .wait
        case .addressed(_, .correctionDue): newSession = false
        case .focus, .input, .completed: break
        }
        self.answer = answer
        self.protected = protected
        self.typed = typed
        self.newSession = newSession
    }

    // One budget for an event, counted from when it came: its settings, what is owed
    // and each request share it.
    @MainActor
    struct Budget {
        private let policy: WaitPolicy
        private let start: UInt64
        private let end: UInt64

        // IMK can call in the middle of an event, for this input or another.
        // What comes inside has no more time than what it interrupted.
        private static var outer: Budget?

        static func within<T>(_ policy: WaitPolicy, from start: UInt64, _ body: (Budget) -> T) -> T {
            let before = outer
            let budget = Budget(policy: policy, start: start, end: before?.patience(protected: false).deadline ?? .max)
            outer = budget
            defer { outer = before }
            return body(budget)
        }

        func patience(protected: Bool) -> Patience {
            let answer = protected ? policy.protected : policy.answer
            let own = start + MozcLink.limit(answer)
            return Patience(answer: answer, deadline: min(end, own), cutShort: end < own,
                            typed: policy.typed, newSession: policy.newSession)
        }
    }
}
