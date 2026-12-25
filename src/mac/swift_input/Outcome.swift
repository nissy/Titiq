// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqSplitMark

// What answers a call. Each family answers one kind of call: the field's
// preparation, another host call, a request to the server or a write.
enum Outcome: Sendable {
    case prepared(succeeded: Bool, capabilities: FieldCapabilities = [.selectedRange, .surroundingText],
                  settings: SettingsReading? = nil)
    case host(HostAnswer)
    case server(RequestID, ServerAnswer)
    case wrote(WriteOrdinal, WriteOutcome)
}

// The converter's settings, as the field asked for them. unread: the converter
// did not answer, which says nothing of the field (#478). refused: the field
// was not bound, or is not current any more.
enum SettingsReading: Sendable {
    case read(InputSettings), unread, refused

    var isUnread: Bool { if case .unread = self { true } else { false } }
    var value: InputSettings? { if case .read(let settings) = self { settings } else { nil } }
}

enum HostAnswer: Sendable {
    case settingsRefreshed(InputSettings?)
    case observed(Observation)
    case recovered(RecoveryResult)
    case checked(MarkStatus)
    case readSelection(Protection, Observed<SelectedText>)
    case externalDone
    case presented(succeeded: Bool)
    // The answer to one request to show a list: its receipt, or nil if the
    // list was refused.
    case candidatesPresented(CandidateRequestID, CandidateReceipt?)
    case scheduled(ReservationID, succeeded: Bool)
}

enum ServerAnswer: Sendable {
    case cancelledBeforeCall
    case replied(Reply, protection: Protection? = nil, targetValid: Bool = true)
}

// What a stage awaits: the answer of one call (EditStage.completion).
enum Completion: Equatable {
    case prepare, settings, observation, recovery, check, selection, external, presentation
    case candidates(CandidateRequestID)
    case schedule(ReservationID), request(RequestID), write(WriteOrdinal)
}

// The one place that says which call an answer answers (#362). A stage says
// what it awaits (EditStage.completion); an answer answers it only if it is
// that very completion and came from the call as started or not.
extension Outcome {
    func answers(_ awaited: Completion, started: Bool) -> Bool {
        switch self {
        case .prepared: return awaited == .prepare
        case .host(let answer): return awaited == answer.completion
        case .server(let id, .cancelledBeforeCall): return awaited == .request(id)
        case .server(let id, .replied): return awaited == .request(id) && started
        case .wrote(let ordinal, let outcome): return awaited == .write(ordinal) && started == outcome.attempted
        }
    }
}

extension HostAnswer {
    var completion: Completion {
        switch self {
        case .settingsRefreshed: return .settings
        case .observed: return .observation
        case .recovered: return .recovery
        case .checked: return .check
        case .readSelection: return .selection
        case .externalDone: return .external
        case .presented: return .presentation
        case .candidatesPresented(let request, _): return .candidates(request)
        case .scheduled(let id, _): return .schedule(id)
        }
    }
}

extension WriteOutcome {
    // For ordinary writes only. A commit still needs its matching receipt.
    var canSettle: Bool {
        switch self {
        case .confirmed, .insertedAtEnd, .unlocatedPrefix: return true
        case .notAttempted, .occupied, .unproven, .protectionChanged, .prefix, .targetChanged, .unconfirmed, .undo:
            return false
        }
    }

    enum PrefixContinuation {
        case unlocated, deferred, immediate, verify(TitiqSplitOrigin)
    }

    // Nil leaves the prior edit in place. Only the current call can use
    // immediate or verify, and only if the corresponding remainder survived.
    var prefixContinuation: PrefixContinuation? {
        switch self {
        case .notAttempted, .occupied, .unproven, .protectionChanged, .unconfirmed: return nil
        case .unlocatedPrefix: return .unlocated
        case .targetChanged, .insertedAtEnd, .undo: return .deferred
        case .confirmed: return .immediate
        case .prefix(let origin): return .verify(origin)
        }
    }
}
