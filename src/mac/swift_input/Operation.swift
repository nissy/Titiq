// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqSplitMark

struct Event: Sendable {
    // Who an event comes from (#362): a field gaining or losing focus, the
    // user's input in a field, something addressed to one operation, or the
    // answer to a call an operation made.
    enum Kind: Sendable {
        case focus(Owner, Focus)
        case input(Owner, Input)
        case addressed(Token, Addressed)
        case completed(Token, Outcome)
    }

    // Facts about the original keyDown. Keep neither the characters
    // nor the NSEvent across an application call.
    struct Press: Sendable {
        let hasLiteral: Bool
        let delegated: KeyKind
    }

    let uptimeNanoseconds: UInt64
    let kind: Kind
    let press: Press?

    init(uptimeNanoseconds: UInt64, kind: Kind, hasLiteral: Bool = false, delegated: KeyKind? = nil) {
        self.uptimeNanoseconds = uptimeNanoseconds
        self.kind = kind
        if case .input(_, .key(let key)) = kind {
            press = Press(hasLiteral: hasLiteral, delegated: delegated ?? key)
        } else {
            press = nil
        }
    }
}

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
    let press: Event.Press?
    var key: KeyKind? {
        if case .key(let key) = trigger { return key }
        if case .modifier(let key) = trigger { return key }
        return nil
    }

    init(token: Token, trigger: Trigger, time: UInt64, revision: UInt32, afterTyping: DeferredModeKey? = nil,
         native: KeyKind? = nil, press: Event.Press? = nil) {
        self.native = native
        self.press = press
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
