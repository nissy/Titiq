// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// Once a different edit takes ownership, keep only the outstanding
// completion, key answer and word registration. Never retain the client's
// text for cleanup.
struct ExecutionLedger {
    // What the application is told of the key when its call returns. A key
    // that goes on does so only where no mark is left for it to replace (#478).
    enum Answer {
        case decided(Disposition), unlessMarked
        // A later key took over before dispatch. Only this field, with no
        // mark that the earlier key could replace, may take the key (#226).
        case overtaken(KeyKind.MarkRisk)

        func disposition(mark: Mark?) -> Disposition {
            switch self {
            case .decided(let disposition): disposition
            case .unlessMarked: mark == nil ? .passThrough : .consumed
            case .overtaken(let risk):
                mark.map { risk.replaces(protected: $0.metProtection) } == true ? .consumed : .passThrough
            }
        }
    }
    struct Entry {
        let completion: Completion
        let answer: Answer?
        let started: Bool
        let blocksServer: Bool
        // Opening the word register does not depend on the field; the field
        // only supplies its initial text (#261).
        let registering: Bool

        func afterDeparture() -> Entry {
            guard case .overtaken? = answer else { return self }
            return Entry(completion: completion, answer: .decided(.consumed), started: started,
                         blocksServer: blocksServer, registering: registering)
        }
    }
    private var pending: [Token: Entry] = [:]

    mutating func retire(_ token: Token, _ entry: Entry) { pending[token] = entry }

    // Even a return to the same field cannot undo an intervening departure.
    // The settings-unread rule (#478) keeps its own answer.
    mutating func leaveOwner() {
        if !pending.isEmpty { pending = pending.mapValues { $0.afterDeparture() } }
    }

    // A call that held the server is still running underneath, as when the
    // application handles a key inside insertText. Nothing new starts in the
    // same field until it returns: not after a new activation either, as the
    // old controller kept insertingEdit_ (#371). Replies are still matched by
    // their own token, activation included.
    func blocks(_ owner: Owner) -> Bool {
        pending.contains {
            $0.value.blocksServer && $0.key.owner.controller == owner.controller && $0.key.owner.field == owner.field
        }
    }

    // An old reply cannot authorize another operation. Consume its receipt
    // only for the answer to the call it awaits, even if the caller reuses the
    // same ID: the rule is the current operation's (Outcome.answers).
    mutating func settle(_ token: Token, _ outcome: Outcome, mark: Mark?) -> Step? {
        guard let entry = pending[token] else { return nil }
        guard outcome.answers(entry.completion, started: entry.started) else { return Step.idle }
        if entry.registering {
            pending[token] = Entry(completion: .external, answer: entry.answer, started: true,
                                   blocksServer: entry.blocksServer, registering: false)
            return .perform(.external(token, .registerWord(selection: nil)))
        }
        pending.removeValue(forKey: token)
        return entry.answer.map { .finish($0.disposition(mark: mark)) } ?? Step.idle
    }
}
