// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqBridge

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
    // The event may take as long as a key. One that ran out of less says
    // little about the converter.
    let full: Bool
    // A key the converter converts, typed by the user.
    let typed: Bool
    // Whether a lost session may be made again.
    let newSession: Bool
}

// The one place that decides it, from the event, the mark recorded when it
// came and protection.
struct WaitPolicy {
    let answer: Patience.Answer
    let marked: Bool
    // An application waits for the answer to a key, and only so long.
    let isKey: Bool
    private let full: Bool
    private let protected: Patience.Answer
    private let typed: Bool
    private let newSession: Bool

    init(_ event: Event.Kind, marked: Bool) {
        var (answer, protected) = (Patience.Answer.leave, Patience.Answer.leave)
        var (full, typed, newSession, isKey) = (false, false, true, false)
        switch event {
        case .input(_, .key(let key)):
            isKey = true
            switch key {
            // They only switch, whatever the converter does.
            case .kana, .eisu: break
            case .unmapped: break
            case .character, .shiftCharacter, .backslash:
                (answer, protected, full, typed) = (.wait, .ask, true, true)
            // The application takes them where there is nothing to convert.
            case .space, .return, .delete, .escape, .tab, .arrow, .other, .directCommand:
                (answer, protected, full, typed) = (marked ? .wait : .ask, .ask, marked, true)
            }
        case .addressed(_, .candidate): (answer, full) = (.wait, true)
        case .addressed(_, .correctionDue): newSession = false
        // The end of a word, and what may bring one back.
        case .input(_, .submit), .focus(_, .deactivate): full = marked
        case .input(_, .reedit): full = true
        case .focus, .input, .completed: break
        }
        self.answer = answer
        self.marked = marked
        self.isKey = isKey
        self.full = full
        self.protected = protected
        self.typed = typed
        self.newSession = newSession
    }

    // How long after it came an event may still begin a write.
    static func writeLimit(marked: Bool) -> UInt64 { MozcLink.limit(marked ? .markedWrite : .write) }

    // One budget for an event, counted from when it came: its settings, what is owed
    // and each request share it.
    @MainActor
    struct Budget {
        private let policy: WaitPolicy
        private let start: UInt64
        private let end: UInt64
        // How long ago it was sent, when it came.
        private let age: UInt64
        // Of the event that is not in the middle of another.
        private let first: WaitPolicy
        private let came: UInt64

        // IMK can call in the middle of an event, for this input or another.
        // An application waits for all of it together.
        private static var outer: Budget?

        static func within<T>(_ policy: WaitPolicy, from start: UInt64, at now: UInt64 = 0, age: UInt64 = 0,
                              _ body: (Budget) -> T) -> T {
            let before = outer
            let budget = Budget(policy: policy, start: start, end: before?.end ?? start + MozcLink.limit(.event),
                                age: age, first: before?.first ?? policy, came: before?.came ?? now)
            outer = budget
            defer { outer = before }
            return body(budget)
        }

        func patience(protected: Bool) -> Patience {
            let full = policy.full && !protected
            let limit = MozcLink.limit(full ? .key : .brief)
            // A key that comes late only looks whether the converter answers.
            let room = WaitPolicy.writeLimit(marked: policy.marked)
            let left = max(MozcLink.limit(.brief), room > age ? room - age : 0)
            let deadline = min(end, start + min(limit, left))
            return Patience(answer: protected ? policy.protected : policy.answer, deadline: deadline,
                            cutShort: deadline < start + limit, full: full, typed: policy.typed,
                            newSession: policy.newSession)
        }

        // The application may have acted on the key itself before a write that
        // begins now is over (#478).
        func isLate(at now: UInt64, marked: Bool) -> Bool {
            first.isKey && now > came && now - came > WaitPolicy.writeLimit(marked: marked)
        }
    }
}
