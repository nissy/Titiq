// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

@testable import TitiqInput

// What a CoreRig logs, in order, for a test to compare.
extension CoreRig {
    enum Action: Equatable {
        case observe, readSelection, check, prepare, refreshSettings, testKey, key, submit, reset
        case callback(Reply.CallbackAction?), external, toggle, mode(InputMode), reconvert, candidate, correct
        case prepareUndo(UInt64), undo(UInt64), commitRaw
        case permit, mark, commit, show, hide, displayMode, reserve, cancel
        case finish(Disposition), delegate
    }
}

extension CoreRig.Action {
    // What a test compares: turning on is a change of mode, and the details
    // of a candidate or a correction are in `requests`.
    init(_ kind: Request.Kind) {
        switch kind {
        case .testKey: self = .testKey
        case .key: self = .key
        case .submit: self = .submit
        case .resetContext: self = .reset
        case .turnOff: self = .mode(.direct)
        case .mode(let mode), .turnOn(let mode): self = .mode(mode)
        case .callback(let command): self = .callback(command.action)
        case .prepareUndo(let id): self = .prepareUndo(id)
        case .undo(let id): self = .undo(id)
        case .reconvert, .correct, .candidate, .toggleKana, .commitRaw: self = Self.conversion(kind)
        }
    }

    // The requests that change how the reading is shown or converted.
    private static func conversion(_ kind: Request.Kind) -> Self {
        switch kind {
        case .reconvert: .reconvert
        case .correct: .correct
        case .toggleKana: .toggle
        case .commitRaw: .commitRaw
        case .candidate: .candidate
        default: preconditionFailure("not a request init(_:) hands here")
        }
    }
}

extension CoreRig.Action {
    init(_ presentation: Presentation) {
        switch presentation {
        case .showCandidates: self = .show
        case .hideCandidates: self = .hide
        case .mode: self = .displayMode
        }
    }

    init(_ schedule: CorrectionSchedule) {
        if case .reserve = schedule { self = .reserve } else { self = .cancel }
    }

    // An effect no test scripts.
    init(unscripted effect: Effect) {
        switch effect {
        case .check, .recover: self = .check
        case .prepare: self = .prepare
        default: self = .external
        }
    }
}
