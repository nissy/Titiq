// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import Foundation

// Interpret the platform source ID; do not infer a mode from an unknown ID.
private enum SystemInputMode: String {
    case hiragana = "com.apple.inputmethod.Japanese"
    case roman = "com.apple.inputmethod.Roman"

    var requested: TQTrialInputMode { self == .hiragana ? .hiragana : .direct }
}

extension TQTrialInputMode {
    init?(sourceIdentifier: String) {
        guard let mode = SystemInputMode(rawValue: sourceIdentifier) else { return nil }
        self = mode.requested
    }
}

struct ModeProof {
    let requested: TQTrialInputMode
    let caret: NSRange
    let revision: UInt64?

    init?(_ requested: TQTrialInputMode, _ fact: TQTrialObserved) {
        guard !fact.secure, fact.marked?.rangeValue.length == 0,
              let caret = fact.caret?.rangeValue, caret.location != NSNotFound, caret.length == 0 else { return nil }
        self.requested = requested
        self.caret = caret
        revision = fact.revision?.uint64Value
    }

    func matches(_ fact: TQTrialObserved) -> Bool {
        !fact.secure && fact.marked?.rangeValue.length == 0 && fact.caret?.rangeValue == caret &&
            (revision == nil || revision == fact.revision?.uint64Value)
    }
}

// This is a transition of the same edit owner, not a mode cache in the port.
extension State {
    mutating func routeMode(_ key: Stroke, _ host: AnyObject) -> Action? {
        if let requested = key.mode { return requestMode(requested, host) }
        switch active?.mode {
        case .hiragana: return nil
        case .direct: return key.plainLetter ? .delegateKey : .consumeKey
        case nil: return .consumeKey
        }
    }

    mutating func requestMode(_ requested: TQTrialInputMode, _ host: AnyObject) -> Action {
        guard active?.mode != requested, edit?.composition.hasNoOwnedMark == true else { return .consumeKey }
        return observe(nextTicket(), host, .command(.mode(requested)))
    }

    mutating func acceptMode(_ ticket: Ticket, _ proof: ModeProof,
                             _ reply: TQTrialReply, _ host: AnyObject) -> Action {
        guard reply.confirmsMode(proof.requested) else { return stop() }
        return observe(ticket, host, .confirm(.mode(proof)))
    }

    mutating func completeMode(_ proof: ModeProof, _ fact: TQTrialObserved) -> Action {
        guard proof.matches(fact) else { return stop() }
        active?.mode = proof.requested
        edit?.composition = .idle
        work = .ready
        return dropList()
    }
}
