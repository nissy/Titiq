// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import Foundation

// Host coordinates are UTF-16. Only the Mozc deletion contract counts
// Unicode scalars. Never use a character count as an NSRange length.
struct Mark {
    let range: NSRange
    let text: String

    func reflected(_ fact: TQTrialObserved) -> Bool {
        !fact.secure && fact.marked?.rangeValue == range &&
            fact.text?.utf16.elementsEqual(text.utf16) == true
    }
}

extension TQTrialEdit {
    var expectedMark: Mark {
        Mark(range: NSRange(location: replacement.location, length: text.utf16.count), text: text)
    }
}

// The same proof of an insertion anchors a split's remainder and a later
// Undo. Only the split is allowed to wait for a moved caret to come back.
struct Insertion {
    let span: Mark
    let length: Int

    init?(_ edit: TQTrialEdit, previousLength: NSNumber?) {
        let range = edit.replacement
        let inserted = edit.expectedMark
        guard let total = previousLength?.intValue, range.location <= total,
              range.length <= total - range.location, inserted.range.length < Int.max - total else {
            return nil
        }
        span = inserted
        length = total - range.length + inserted.range.length
    }

    var caret: NSRange { NSRange(location: NSMaxRange(span.range), length: 0) }

    func reflected(_ fact: TQTrialObserved) -> Bool {
        !fact.secure && fact.marked?.rangeValue.length == 0 &&
            fact.length?.intValue == length &&
            (span.range.length == 0 || fact.text?.utf16.elementsEqual(span.text.utf16) == true)
    }

    func matches(_ fact: TQTrialObserved) -> Bool {
        reflected(fact) && fact.caret?.rangeValue == caret
    }
}

struct Remainder {
    let insertion: Insertion
    let preedit: Preedit
}

// Only the affected span survives. A commit is not an Undo permission
// until the editor reports a consistent revision after the write.
struct UndoSpan {
    let tag: UInt64
    let insertion: Insertion
    let preview: Preedit?

    var span: Mark {
        guard let preview else { return insertion.span }
        return preview.at(insertion.span.range).expectedMark
    }

    var query: TQTrialQuery { TQTrialQuery(probe: span.range, needsCaret: true) }

    func verified(_ fact: TQTrialObserved) -> VerifiedUndo? {
        guard let revision = fact.revision, matches(fact) else { return nil }
        return VerifiedUndo(content: self, revision: revision.uint64Value)
    }

    func matches(_ fact: TQTrialObserved) -> Bool {
        guard let preview else { return insertion.matches(fact) }
        let mark = span
        let caret = NSRange(location: mark.range.location + preview.selection.location, length: 0)
        let total = insertion.length - insertion.span.range.length + mark.range.length
        return mark.reflected(fact) && fact.length?.intValue == total && fact.caret?.rangeValue == caret
    }

    // Both PREPARE_UNDO and UNDO must describe exactly this deletion.
    func restoration(_ reply: TQTrialReply) -> Preedit? {
        let count = insertion.span.text.unicodeScalars.count
        guard reply.received, reply.consumed, !reply.hasOtherEffects, !reply.live,
              reply.correction == nil, !reply.correctionPending, !reply.undo.callback,
              reply.result == nil, reply.undo.length?.intValue == count,
              reply.undo.offset?.intValue == -count, let segments = reply.preedit,
              let restored = Preedit(segments, live: false, caret: reply.preeditCaretUTF16),
              restored.styled.length < Int.max - insertion.length else {
            return nil
        }
        return restored
    }
}

struct VerifiedUndo {
    let content: UndoSpan
    let revision: UInt64

    func matches(_ fact: TQTrialObserved) -> Bool {
        fact.revision?.uint64Value == revision && content.matches(fact)
    }
}

// Held only by the .mark of one edit session; never by the timer itself.
struct ScheduledCorrection {
    let ticket: Ticket
    let packet: AnyObject
    let revision: UInt64
}

struct MarkProof {
    let mark: Mark
    let revision: UInt64

    func matches(_ fact: TQTrialObserved) -> Bool {
        fact.revision?.uint64Value == revision && mark.reflected(fact)
    }
}

struct CaretMarkProof {
    let mark: Mark
    let caret: NSRange
    let revision: UInt64?

    init?(_ mark: Mark, _ fact: TQTrialObserved) {
        guard mark.reflected(fact), let caret = fact.caret?.rangeValue, caret.length == 0,
              caret.location >= mark.range.location, caret.location <= NSMaxRange(mark.range) else { return nil }
        self.mark = mark
        self.caret = caret
        revision = fact.revision?.uint64Value
    }

    func matches(_ fact: TQTrialObserved) -> Bool {
        mark.reflected(fact) && fact.caret?.rangeValue == caret &&
            (revision == nil || revision == fact.revision?.uint64Value)
    }
}

enum Target {
    case mode(ModeProof), selectionStart(SelectionStart)
    case cancel(CaretMarkProof), shorten(CaretMarkProof)
    case verified(MarkProof), navigate(MarkProof)
    case candidate(MarkProof, TQTrialCandidateAction, String)
    case caret(NSRange), mark(Mark), protectedFresh, prefix(Remainder), undo(VerifiedUndo)

    func matches(_ fact: TQTrialObserved) -> Bool {
        switch self {
        case let .caret(range):
            return !fact.secure && fact.marked?.rangeValue.length == 0 && fact.caret?.rangeValue == range
        case let .mark(mark): return mark.reflected(fact)
        case let .cancel(proof), let .shorten(proof): return proof.matches(fact)
        case let .mode(proof): return proof.matches(fact)
        case let .selectionStart(proof): return proof.matches(fact)
        case let .verified(proof), let .navigate(proof), let .candidate(proof, _, _): return proof.matches(fact)
        case let .prefix(rest): return rest.insertion.matches(fact)
        case let .undo(proof): return proof.matches(fact)
        case .protectedFresh: return fact.secure && fact.marked?.rangeValue.length == 0
        }
    }

    static func editing(_ composition: Composition, _ fact: TQTrialObserved) -> Target? {
        if case let .mark(mark, _, _) = composition { return .mark(mark) }
        if fact.secure { return .protectedFresh }
        guard let caret = fact.caret?.rangeValue, caret.location != NSNotFound, caret.length == 0 else {
            return nil
        }
        return .caret(caret)
    }

    func acceptsCommit(_ text: String, keepsMark: Bool) -> Bool {
        switch self {
        case .mark: return true
        case let .candidate(_, .submit, expected):
            return !keepsMark && expected.utf16.elementsEqual(text.utf16)
        default: return false
        }
    }

    var requiresConsumedReply: Bool {
        switch self {
        case .shorten, .navigate: return true
        default: return false
        }
    }

    func acceptsPreedit(_ actual: String, _ reply: TQTrialReply) -> Bool {
        if case .navigate = self {
            return reply.hasRegularPayload && !reply.live && !reply.hasNonEditorPayload &&
                reply.list?.isFocusedConversion == true
        }
        if case .shorten = self { return reply.hasRegularPayload && !reply.live }
        guard case let .candidate(_, action, expected) = self else { return true }
        return action == .select && reply.hasRegularPayload && !reply.live && !reply.hasCandidateWindow &&
            reply.preedit?.count == 1 && expected.utf16.elementsEqual(actual.utf16)
    }

    var replacement: NSRange? {
        switch self {
        case let .caret(range): return range
        case let .mark(mark): return mark.range
        case let .cancel(proof), let .shorten(proof): return proof.mark.range
        case let .verified(proof), let .navigate(proof), let .candidate(proof, _, _): return proof.mark.range
        case let .prefix(rest): return rest.insertion.caret
        case .protectedFresh, .undo, .mode, .selectionStart: return nil
        }
    }
}

struct Stroke {
    let packet: AnyObject
    let code: UInt32
    let intent: TQTrialKeyIntent

    var undo: Bool { intent == .undo }
    var plainLetter: Bool { intent == .ordinary && (97...122).contains(code) }

    var mode: TQTrialInputMode? {
        switch intent {
        case .eisu: return .direct
        case .kana: return .hiragana
        default: return nil
        }
    }
}

enum Origin { case ordinary, continuation }
enum Composition {
    case idle, mark(Mark, Origin, ScheduledCorrection? = nil)
    case deferred(Remainder), committed(VerifiedUndo)

    var hasNoOwnedMark: Bool {
        switch self {
        case .idle, .committed: return true
        default: return false
        }
    }
}

enum Confirmation {
    case commit(Insertion, undoTag: UInt64?)
    case undoPreview(UndoSpan), mode(ModeProof), selectionStarted(SelectionStart, Preedit)

    var query: TQTrialQuery {
        switch self {
        case let .commit(insertion, _): return TQTrialQuery(probe: insertion.span.range, needsCaret: true)
        case let .undoPreview(content): return content.query
        case .mode: return TQTrialQuery(needsCaret: true)
        case let .selectionStarted(proof, _): return TQTrialQuery(probe: proof.anchor.range, selection: .exactMark)
        }
    }
}

enum EditorCommand {
    case key(Stroke, undo: VerifiedUndo?), editMark(Stroke, Mark), mode(TQTrialInputMode)
    case targeted(Target, Request)

    func resolve(_ current: @autoclosure () -> Target?, _ fact: TQTrialObserved) -> (Target?, Request) {
        switch self {
        case let .key(stroke, undo):
            return (undo.map(Target.undo) ?? current(), .key(stroke.packet, secure: fact.secure))
        case let .editMark(stroke, mark):
            let target = CaretMarkProof(mark, fact).flatMap { proof -> Target? in
                if stroke.intent == .escape { return .cancel(proof) }
                guard stroke.intent == .backspace, proof.caret.location == NSMaxRange(mark.range) else { return nil }
                return .shorten(proof)
            }
            return (target, .key(stroke.packet, secure: false))
        case let .targeted(target, request): return (target, request)
        case let .mode(mode): return (ModeProof(mode, fact).map(Target.mode), .switchMode(mode))
        }
    }

    var query: TQTrialQuery {
        if case let .key(_, undo?) = self { return undo.content.query }
        switch self {
        case .editMark, .mode: return TQTrialQuery(needsCaret: true)
        default: return TQTrialQuery()
        }
    }
}

enum Observation {
    case request(ObservedRequest)
    case prefix(Remainder, next: Stroke?)
    case prepare(VerifiedUndo)
    case confirm(Confirmation)
    case schedule(Mark, Origin, TQTrialCorrection)
    case presentation(Presentation)

    static func command(_ command: EditorCommand) -> Self { .request(.editor(command)) }
    static func selection(_ purpose: SelectionObservation) -> Self { .request(.selection(purpose)) }

    var query: TQTrialQuery {
        switch self {
        case let .request(request): return request.query
        case let .prefix(rest, _): return TQTrialQuery(probe: rest.insertion.span.range)
        case let .prepare(proof): return proof.content.query
        case let .confirm(content): return content.query
        case .schedule, .presentation: return TQTrialQuery()
        }
    }
}

enum Followup {
    case mark(Origin, TQTrialCorrection? = nil), listing(Origin, CandidateListing)
    case split(Preedit), prefix(Remainder), resume(Stroke)
    case commit(undoTag: UInt64?), confirm(Confirmation), retire

    func query(for target: Target) -> TQTrialQuery {
        switch target {
        case let .prefix(rest): return TQTrialQuery(probe: rest.insertion.span.range)
        case let .undo(proof): return proof.content.query
        case .cancel: return TQTrialQuery(needsLength: true, needsCaret: true)
        case .shorten: return TQTrialQuery(needsCaret: true)
        case let .selectionStart(proof): return TQTrialQuery(probe: proof.anchor.range, selection: .exactSelection)
        default:
            switch self {
            case .split, .commit: return TQTrialQuery(needsLength: true)
            default: return TQTrialQuery()
            }
        }
    }

    func resolved(for edit: TQTrialEdit, in fact: TQTrialObserved) -> Followup? {
        switch self {
        case let .split(rest):
            guard let proof = Insertion(edit, previousLength: fact.length) else { return nil }
            return .prefix(Remainder(insertion: proof, preedit: rest))
        case let .commit(tag):
            guard let proof = Insertion(edit, previousLength: fact.length) else { return nil }
            return .confirm(.commit(proof, undoTag: tag))
        default: return self
        }
    }
}

extension TQTrialReply {
    private var onlyContent: Bool {
        !hasOtherEffects && !undo.callback && undo.offset == nil && undo.length == nil
    }

    var hasRegularPayload: Bool { onlyContent && correction == nil && !correctionPending }

    // An explicit ignored action can still carry a snapshot, never an effect.
    var knownCandidateRejection: Bool {
        hasConsumption && !consumed && onlyContent && correction == nil && result == nil
    }

    func confirmsMode(_ mode: TQTrialInputMode) -> Bool {
        let japanese = mode == .hiragana
        return received && consumed && activation?.boolValue == japanese && (!japanese || hiragana) &&
            showsEmptyComposition && hasRegularPayload && result == nil && preedit == nil
    }

    func cancellation(_ target: Target) -> TQTrialEdit? {
        guard case let .cancel(proof) = target,
              consumed, !live, hasRegularPayload, showsEmptyComposition,
              result == nil, preedit == nil else { return nil }
        return TQTrialEdit(commit: false, text: "", selection: NSRange(), replacement: proof.mark.range)
    }

    func preeditAction(_ source: Composition?) -> Followup? {
        guard onlyContent, correctionPending == (correction != nil) else { return nil }
        let origin = markOrigin(source)
        if correction == nil, !live, let listing = list?.listing(segments: preedit?.count ?? 0) {
            return .listing(origin, listing)
        }
        return .mark(origin, correction)
    }

    var isUndoRequest: Bool {
        received && consumed && !hasOtherEffects && correction == nil && !correctionPending &&
            undo.callback && result == nil && preedit == nil &&
            undo.offset == nil && undo.length == nil
    }

    func markOrigin(_ source: Composition?) -> Origin {
        guard !live else { return .continuation }
        switch source {
        case .idle, .mark(_, .ordinary, _): return .ordinary
        default: return .continuation
        }
    }

    func committed(_ source: Composition?, _ remaining: Preedit?) -> Followup {
        if let remaining { return .split(remaining) }
        // The Session controls persistence. Its private_input flag is not
        // an instruction to disable local text Undo in a non-secure field.
        guard case .mark(_, .ordinary, _) = source, !live, undo.textResult,
              let tag = undo.tag, tag.uint64Value > 0 else { return .commit(undoTag: nil) }
        return .commit(undoTag: tag.uint64Value)
    }
}
