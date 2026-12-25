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
    // Whether a converter of an old version may be ended for it. Never over a
    // word: that ends first, as it is shown.
    let replaces: Bool
}

// The one place that decides it, from the event, the mark recorded when it
// came and protection.
struct WaitPolicy {
    // Leave: whatever goes on without the converter.
    private struct Terms {
        let answer: Patience.Answer
        let protected: Patience.Answer
        let full: Bool
        let typed: Bool

        init(answer: Patience.Answer = .leave, protected: Patience.Answer = .leave, full: Bool = false,
             typed: Bool = false) {
            self.answer = answer
            self.protected = protected
            self.full = full
            self.typed = typed
        }
    }
    let marked: Bool
    // An application waits for the answer to a key, and only so long.
    let isKey: Bool
    private let terms: Terms
    private let newSession: Bool
    private let replaces: Bool

    // held: letters are held (Hold). What looks for the converter only asks.
    init(_ event: Event.Kind, marked: Bool, held: Bool = false) {
        var terms = Terms()
        var (newSession, isKey) = (true, false)
        switch event {
        case .input(_, .key(let key)): (terms, isKey) = (Self.terms(key, marked: marked, held: held), true)
        case .addressed(_, .candidate): terms = Terms(answer: .wait, full: true)
        case .addressed(_, .correctionDue):
            if held { terms = Terms(answer: .ask, protected: .ask, full: true) } else { newSession = false }
        // The end of a word, and what may bring one back.
        case .input(_, .submit), .focus(_, .deactivate): terms = Terms(full: marked)
        case .input(_, .reedit): terms = Terms(full: true)
        case .focus, .input, .completed: break
        }
        self.terms = terms
        self.marked = marked
        self.isKey = isKey
        self.newSession = newSession
        replaces = held ? terms.answer == .ask : terms.answer == .wait && !marked
    }

    private static func terms(_ key: KeyKind, marked: Bool, held: Bool) -> Terms {
        switch key {
        // They only switch, whatever the converter does.
        case .kana, .eisu, .unmapped: return Terms()
        case .character, .shiftCharacter, .backslash:
            return held ? Terms(answer: .ask, protected: .ask, full: true)
                : Terms(answer: .wait, protected: .ask, full: true, typed: true)
        case .space where held, .other where held: return Terms(answer: .ask, protected: .ask, full: true)
        // The application takes them where there is nothing to convert.
        case .space, .return, .delete, .escape, .tab, .arrow, .other, .directCommand:
            return Terms(answer: marked ? .wait : .ask, protected: .ask, full: marked, typed: true)
        }
    }

    // How long after it came an event may still begin a write.
    static func writeLimit(marked: Bool) -> UInt64 { MozcLink.limit(marked ? .markedWrite : .write) }

    // How often letters that are held are tried (Hold).
    static let lookInterval = MozcLink.limit(.hold)

    // One budget for an event, counted from when it came: its settings, what is owed
    // and each request share it.
    @MainActor
    struct Budget {
        private let policy: WaitPolicy
        private let start: UInt64
        private let end: UInt64
        // How long this input method had kept it waiting, when it came.
        private let age: UInt64
        // Of the event that is not in the middle of another.
        private let first: WaitPolicy
        private let came: UInt64

        // IMK can call in the middle of an event, for this input or another.
        // An application waits for all of it together.
        private static var outer: Budget?
        // When the last events, of any input, kept this one waiting.
        private static var busy: [(from: UInt64, to: UInt64)] = []
        // The age of the first event.
        private let waited: UInt64

        static func within<T>(_ policy: WaitPolicy, from start: UInt64, at now: UInt64 = 0, age: UInt64 = 0,
                              _ body: (Budget) -> T) -> T {
            let before = outer
            let budget = Budget(policy: policy, start: start, end: before?.end ?? start + MozcLink.limit(.event),
                                age: age, first: before?.first ?? policy, came: before?.came ?? now,
                                waited: before?.waited ?? age)
            outer = budget
            defer { outer = before }
            return body(budget)
        }

        // The outermost event is over.
        static func ended(from start: UInt64, at now: UInt64) {
            guard outer == nil, now > start else { return }
            busy.append((start, now))
        }

        // How long the events right before now kept one waiting that was sent
        // then. After a pause this input method was free: what came later than
        // that waited for its application, which counts only from when it
        // sends the key.
        static func blocked(since sent: UInt64, until now: UInt64) -> UInt64 {
            let pause = MozcLink.limit(.brief)
            var (free, total) = (now, UInt64(0))
            func add(_ start: UInt64, _ end: UInt64) {
                total += end > max(start, sent) ? end - max(start, sent) : 0
                free = start
            }
            if let outer { add(outer.came, now) }
            busy.removeAll { $0.to > now || now - $0.to > 10 * MozcLink.limit(.write) }
            for event in busy.reversed() {
                guard free <= event.to + pause else { break }
                add(event.from, event.to)
            }
            return total
        }

        func patience(protected: Bool) -> Patience {
            let full = policy.terms.full && !protected
            let limit = MozcLink.limit(full ? .key : .brief)
            // A key that comes late only looks whether the converter answers.
            let room = WaitPolicy.writeLimit(marked: policy.marked)
            let left = max(MozcLink.limit(.brief), room > age ? room - age : 0)
            let deadline = min(end, start + min(limit, left))
            return Patience(answer: protected ? policy.terms.protected : policy.terms.answer, deadline: deadline,
                            cutShort: deadline < start + limit, full: full, typed: policy.terms.typed,
                            newSession: policy.newSession, replaces: policy.replaces && !protected)
        }

        // The application may have acted on the key itself before a write that
        // begins now is over (#478).
        func isLate(at now: UInt64, marked: Bool) -> Bool {
            first.isKey && now >= came && now - came + waited > WaitPolicy.writeLimit(marked: marked)
        }
    }
}
