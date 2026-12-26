// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqSplitMark

// What one operation carries from its start to its end: what began it, what
// comes next, and the evidence it gathers on the way. Core owns the state.
enum Trigger {
    case activate(changed: Bool), deactivate, key(KeyKind), modifier(KeyKind), submit, mode(InputMode), reedit
    case candidate(CandidateAction), callback(Reply.Callback), cursor, click, toolResult(Reply), registerWord
}

enum FollowUp {
    case finish, route, retryCharacter, afterMode, delegateInitial, delegateRemainder
    // restart: the session is reset, and then the unsent key resumes.
    case present, schedule, resume, reset, restart
    // retryAfterReset: the character of a request that failed is sent again,
    // only to a session that no longer has the word it ended.
    case retryAfterReset
    case applyReply, launchTool, callback, prepare, observeFreshKey
}

enum CheckPurpose {
    case redraw, continuing, beforeUndo, afterPreview, afterSelection
}

// An IMK call may outlive its edit. The receipt cannot restore any field data.
final class InputContext {
    let token: Token
    let trigger: Trigger
    private(set) var afterTyping: DeferredModeKey?

    func appendModeKey(_ key: KeyKind, at time: UInt64) -> Bool {
        afterTyping?.append(key, at: time) == true
    }

    let time: UInt64
    // The context revision this operation belongs to. See Core.continues.
    var revision: UInt32
    var disposition: Disposition?
    var following: FollowingInput?
    let native: KeyKind?
    // Option can map to a character too. Only the original plain key
    // supplies text, and only that fact survives admission.
    let hasLiteral: Bool
    var key: KeyKind? {
        if case .key(let key) = trigger { return key }
        if case .modifier(let key) = trigger { return key }
        return nil
    }

    init(token: Token, trigger: Trigger, time: UInt64, revision: UInt32, afterTyping: DeferredModeKey? = nil,
         native: KeyKind? = nil, hasLiteral: Bool = false) {
        self.native = native
        self.hasLiteral = hasLiteral
        self.afterTyping = afterTyping
        self.token = token
        self.trigger = trigger
        self.time = time
        self.revision = revision
    }
}

// An operation follows the context revision only while nothing changed it.
extension Core {
    func continues(_ context: InputContext) -> Bool { context.revision == revision }

    // An operation that resets or finishes an old mark on its way goes on.
    func advanceContext(within context: InputContext) {
        let continuing = continues(context)
        advanceContext()
        if continuing { context.revision = revision }
    }
}

enum HostResult {
    case settings, observation, recovery, checking(CheckPurpose), selection
    case external, presenting, presentingCandidates(CandidateRequestID), scheduling(ReservationID)
}
