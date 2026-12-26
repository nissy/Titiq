// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

enum Focus: Sendable {
    // `live`: the fields of this input that are still there (#353).
    case activate(live: Set<FieldID>)
    case deactivate
}

// The user's input in a field. What each needs before it starts is its
// Admission.
enum Input: Sendable {
    case key(KeyKind), modifier(KeyKind)
    // A key only the application may act on, while a refused split protects a word.
    case native(KeyKind)
    case mode(InputMode)
    case submit
    case reedit
    case click, cursor, registerWord, toolResult(Reply)
}

// Addressed to one operation: a candidate of its list, or its correction.
enum Addressed: Sendable {
    case candidate(CandidateAction)
    case correctionDue(DueNotice)
}

// What an input needs of the core before it starts (#362). Only these
// combinations exist; Core.admits judges each, and Core.refusal says how an
// input it turns away is answered. A commit alone is taken after the field
// was left, as IMK sends it then (#371).
enum Admission {
    // The active field's owner.
    case activeOwner
    // The active owner, not still being prepared.
    case preparedOwner
    // The active owner, with no operation under way.
    case freeOwner
    // As freeOwner, in a field that was prepared.
    case preparedFree
    // As preparedFree, in a composition (a cursor move) or with none (a reedit).
    case editingOwner, idleOwner
    // As preparedFree, a result to apply, no remainder, and no mark being
    // recovered.
    case toolResult(applies: Bool)
    // The owner, active or not, not still being prepared and with no
    // remainder: a commit IMK asks for. What else it needs depends on the
    // stage (Core.submit).
    case submission
}

extension Input {
    var isKey: Bool {
        switch self {
        case .key, .native: true
        default: false
        }
    }

    var admission: Admission {
        switch self {
        case .click: .activeOwner
        case .key, .modifier: .preparedOwner
        case .native: .preparedFree
        case .mode: .preparedFree
        case .registerWord: .freeOwner
        case .cursor: .editingOwner
        case .reedit: .idleOwner
        case .toolResult(let reply): .toolResult(applies: reply.result != nil)
        case .submit: .submission
        }
    }
}
