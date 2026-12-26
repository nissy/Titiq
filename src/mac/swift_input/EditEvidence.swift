// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqSplitMark

// The text the user chose to convert, and the protection it was read under:
// a change of protection, in either direction, ends the conversion.
struct Conversion {
    let text: SelectedText
    let protection: Protection
    // Taken over by a key that came before the answer was written (#400).
    let carried: Bool
}

// What the current operation has learnt about the field. Only an
// EvidenceSlot, below, makes one, and always anew: no saved copy can be put
// back, so a field once seen protected stays so for the operation (#257,
// #360). When it is renewed is the state lint's (EditState.renewEvidence).
@MainActor
final class EditEvidence {
    var shiftedMark = false
    var reportedLength: Int?
    // The mark as this operation's look found it, and what else it showed.
    var report: ObservedRange?
    var sight = MarkSight.nothing
    // What the field still reports of a mark that is no longer ours.
    var leftover: ReportedSpan?
    // Where a check that found our text at its place saw the mark reported.
    var provenStart: Int?
    // A write of this operation showed its word.
    var showedWord = false
    var followingFrom: FollowingInput?
    // Two facts with different lifetimes (#257). `privacy` decides what may
    // be read, sent or learnt: once the operation met protection it stays
    // private. `protection` is the field as last seen, which a write must
    // match. Both change only through `adopt`.
    private(set) var privacy = Protection.normal
    private(set) var protection = Protection.normal
    func adopt(_ seen: Protection) {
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
    var observed: Bool {
        if case .unobserved = access { return false }
        return true
    }
    var splitPath: TitiqSplitPath {
        guard case .valid(let initial) = access else { return .blocked }
        return TitiqSplitPathForWrite(initial, protection == .protected)
    }
    var selection: DocumentRange?
    // Predicted lengths after a write can prove a destination but never
    // authorize a later automatic correction. Only this operation's actual
    // length query can do that. nil means the query has not been made.
    private(set) var observedPositiveLength: Bool?
    var documentLength: Int? { didSet { observedPositiveLength = nil } }

    func observeLength(_ length: Int?) {
        documentLength = length
        observedPositiveLength = (length ?? 0) > 0
    }
    // In this operation the session went on, or the field is to get text the
    // session does not know. Until the write starts, a departure must reset
    // the one and recover the mark of the other (needsResetOnDeparture).
    // `reply` cannot tell: it is what to display, and an answer that displays
    // nothing drops it and still owes its write (#399). It is never taken
    // back: the stage, not this, knows that the write has started. A write
    // planned again before it starts (planAgain) still owes the same, and one
    // that started is not planned again without another request.
    private(set) var outOfStep = false
    func fallOutOfStep() { outOfStep = true }
    // A new reply drops the proof that belonged to the previous one.
    var reply: Reply? { didSet { continuedList = nil } }
    // The shown list a correction poll proved this reply continues
    // (continuingSuggestion). Set after the reply it belongs to.
    var continuedList: ListID?
    var selected: Conversion?
    var doubleTap = false
    var nextModeKey: DeferredModeKey?
    var restoring = false
    // The converter has an initial reading not yet shown (#408). Keep its
    // original caret until the write starts or the reset has answered.
    var initialCaret: DocumentRange?
    var typingTarget: TypingTarget?
    // This key began while a split's rest waited: if it ends with the rest
    // still waiting, it was stopped.
    var resumedRemainder = false
    var modeTarget: InputMode?
    var correctionLength: UInt32 = 0
    var reconversionCallback: Reply.Callback?
    var retryTap = false
    var registering = false
    // A write was not begun, for it came too late (WaitPolicy.Budget.isLate).
    var late = false

    fileprivate init() {}
}

// The one current evidence of an EditState. Its evidence can be replaced
// only by a new one; the class holds nothing else, so no other code in this
// file reaches EditEvidence's initializer.
@MainActor
final class EvidenceSlot {
    private(set) var current = EditEvidence()

    func renewEvidence() { current = EditEvidence() }
}
