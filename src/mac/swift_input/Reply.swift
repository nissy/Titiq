// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

// Values from one completed Client call. Lifecycle decisions belong to the
// receiver. No call at all is a different event, not an empty Reply.
struct Reply: Sendable {
    enum Error: Equatable, Sendable {
        // other: a code the bridge does not name, a failure.
        case success, failure, restoreFailed, other
    }

    struct Status: Sendable {
        let activated: Bool?
        let mode: InputMode?
        let comebackMode: InputMode?
        let undoAvailable: Bool?
    }

    struct Commit: Sendable {
        let text: String
        let key: String?
        let cursorOffset: Int32?
        let undoID: UInt64?
    }

    struct Segment: Sendable {
        let highlighted: Bool
        let value: String
        let scalarCount: UInt32
        let key: String?
        let pendingRoman: Bool?
        let correctedReading: String?
    }

    struct Preedit: Sendable {
        let cursor: UInt32?
        let highlightedPosition: UInt32?
        let toggleable: Bool?
        let segments: [Segment]
        var text: String { segments.map(\.value).joined() }
    }

    // Signed scalar coordinates relative to the caret, never NSRange.
    struct Deletion: Sendable {
        let offset: Int32?
        let length: Int32?
    }

    struct Callback: Sendable {
        // nil: the callback carries no command.
        let action: CallbackAction?
        let generation: UInt32?
        let reading: String?
        let delayMilliseconds: UInt32?
        // For correction callbacks only: false identifies an explicit wait.
        var automaticLiveCorrection: Bool?
        // The command itself stays in Mozc's encoding, including fields
        // such as command_sequence_generation used for delayed bindings.
        var commandData: Data?
        // Titiq's own (Unsent.swift).
        var looksForConverter = false
    }

    struct Live: Sendable {
        let conversion: Bool?
        let pending: Bool?
        let reading: Bool?
        let correctionPending: Bool?
        let precedingTextRequestLength: UInt32?
    }

    // A tool a reply or the input menu opens, named by the bridge.
    enum Tool: Sendable { case config, dictionary, wordRegister }
    // What the controller does with a callback's command, named by the
    // bridge. Every command without a branch here is forwarded as it came.
    enum CallbackAction: Sendable { case correction, reconvert, undo, other }

    let sent: Bool
    let sessionID: UInt64?
    let error: Error?
    let consumed: Bool?
    let privateInput: Bool?
    let mode: InputMode?
    let status: Status?
    let result: Commit?
    let preedit: Preedit?
    let deletion: Deletion?
    let candidates: CandidatePage?
    var callback: Callback?
    let live: Live
    let replayKeyAfterCommit: Bool?
    var renderData: Data?
    var launchTool: Tool?
    var url: String?
    // Set only on an answer about letters that are held (Hold).
    var unsent: Unsent?

    // The session should not have scheduled this in the first place.
    // Never arm (or immediately dispatch) a stray automatic correction.
    // Explicit Space and reconversion use the same callback command.
    mutating func discardAutomaticCorrection() {
        // Session shows the live result for typing, only the reading for
        // an explicit check. Match both signals, regardless of key binding.
        guard callback?.isCorrection == true else { return }
        if live.conversion == true || callback?.automaticLiveCorrection != false { callback = nil }
    }

    var succeeded: Bool { sent && (error == nil || error == .success) }
}
