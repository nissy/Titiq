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
    case finish, route, retryCharacter, afterMode
    case present, schedule, resume, reset
    case applyReply, launchTool, callback, prepare, observeFreshKey
}

enum CheckPurpose {
    case redraw, continuing, beforeUndo, afterPreview, afterSelection
}

// An IMK call may outlive its edit. The receipt cannot restore any field data.
final class InputContext {
    let token: Token
    let trigger: Trigger
    let time: UInt64
    // The context revision this operation belongs to. See Core.continues.
    var revision: UInt32
    var disposition: Disposition?
    var key: KeyKind? {
        if case .key(let key) = trigger { return key }
        if case .modifier(let key) = trigger { return key }
        return nil
    }

    init(token: Token, trigger: Trigger, time: UInt64, revision: UInt32) {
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

struct EditEvidence {
    // Two facts with different lifetimes (#257). `privacy` decides what may
    // be read, sent or learnt: once the operation met protection it stays
    // private. `protection` is the field as last seen, which a write must
    // match. Both change only through `adopt`.
    private(set) var privacy = Protection.normal
    private(set) var protection = Protection.normal
    mutating func adopt(_ seen: Protection) {
        protection = seen
        if seen == .protected { privacy = .protected }
    }

    // The evidence a split write rests on. Once invalidated by a change of
    // protection it never returns within the operation.
    enum Access { case unobserved, valid(TitiqSplitAccess), invalidated }
    var access = Access.unobserved
    var invalidated: Bool {
        if case .invalidated = access { return true }
        return false
    }
    var splitPath: TitiqSplitPath {
        guard case .valid(let initial) = access else { return .blocked }
        return TitiqSplitPathForWrite(initial, protection == .protected)
    }
    var selection: DocumentRange?
    var documentLength: Int?
    // A new reply drops the proof that belonged to the previous one.
    var reply: Reply? { didSet { continuedList = nil } }
    // The shown list a correction poll proved this reply continues
    // (continuingSuggestion). Set after the reply it belongs to.
    var continuedList: ListID?
    var selected: SelectedText?
    var doubleTap = false
    var restoring = false
    var typingTarget: TypingTarget?
    var protectedMark: DocumentRange?
    var modeTarget: InputMode?
    var correctionLength: UInt32 = 0
    var reconversionCallback: Reply.Callback?
    var retryTap = false
    var previousMode: InputMode
    var registering = false
}

enum HostResult {
    case settings, observation, recovery, checking(CheckPurpose), selection
    case external, presenting, presentingCandidates(CandidateRequestID), scheduling(ReservationID)
}
