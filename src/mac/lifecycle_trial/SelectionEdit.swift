// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import Foundation

enum Origin { case ordinary, continuation, selected(SelectionOriginal, markRevision: UInt64) }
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

// The edited mark is held by Composition. Only the restoration source
// survives across a selection edit, for as long as the same edit owns it.
struct SelectionOriginal {
    let start: Int
    let text: String
}

struct SelectionStroke {
    enum Operation: Equatable { case shorten, append, restore }

    let key: Stroke
    let confirmed: MarkProof
    let original: SelectionOriginal
    let operation: Operation

    var mark: Mark { confirmed.mark }

    init?(_ key: Stroke, _ confirmed: MarkProof, _ original: SelectionOriginal) {
        switch key.intent {
        case .escape: operation = .restore
        case .backspace: operation = .shorten
        case .ordinary where key.plainLetter: operation = .append
        default: return nil
        }
        self.key = key
        self.confirmed = confirmed
        self.original = original
    }

    var query: TQTrialQuery { TQTrialQuery(probe: mark.range, selection: .exactMark) }

    func matchesMetadata(_ fact: TQTrialObserved) -> Bool {
        guard !fact.secure, fact.marked?.rangeValue == mark.range, let total = fact.length?.intValue,
              mark.range.location == original.start, mark.range.location >= 0, mark.range.length > 0,
              mark.range.location <= total, mark.range.length <= total - mark.range.location else { return false }
        let caret = NSRange(location: NSMaxRange(mark.range), length: 0)
        return fact.caret?.rangeValue == caret && fact.revision?.uint64Value == confirmed.revision
    }
}

struct SelectionEditProof {
    let input: SelectionStroke
    let documentLength: Int

    init?(_ input: SelectionStroke, _ fact: TQTrialObserved) {
        guard input.matchesMetadata(fact), input.confirmed.matches(fact),
              let length = fact.length?.intValue else { return nil }
        self.input = input
        documentLength = length
    }

    func matchesMetadata(_ fact: TQTrialObserved) -> Bool {
        input.matchesMetadata(fact) && fact.length?.intValue == documentLength
    }

    func matches(_ fact: TQTrialObserved) -> Bool {
        matchesMetadata(fact) && input.confirmed.matches(fact)
    }

    func proposal(_ reply: TQTrialReply) -> (TQTrialEdit, SelectionWritten)? {
        guard reply.received, reply.hasConsumption, reply.consumed, !reply.live, reply.hasRegularPayload,
              !reply.hasNonEditorPayload, !reply.hasCandidateWindow, reply.list == nil, reply.undo.tag == nil,
              let proposal = proposedContent(reply),
              let insertion = Insertion(proposal.edit, previousLength: NSNumber(value: documentLength)) else {
            return nil
        }
        let written = SelectionWritten(insertion: insertion, prior: input.confirmed.revision, source: proposal.source)
        return (proposal.edit, written)
    }

    private func proposedContent(_ reply: TQTrialReply) -> (edit: TQTrialEdit, source: SelectionOriginal?)? {
        if input.operation == .restore {
            guard let text = reply.result, reply.undo.textResult, reply.resultCursorOffset == 0,
                  reply.preedit == nil, reply.showsEmptyComposition,
                  text.utf16.elementsEqual(input.original.text.utf16) else { return nil }
            // This is the existing source restored into the current mark,
            // not a new commit/Undo or permission to use the old range.
            return (TQTrialEdit(commit: true, text: text, selection: NSRange(), replacement: input.mark.range), nil)
        }
        guard reply.result == nil, let segments = reply.preedit,
              let preedit = Preedit(segments, live: false, caret: reply.preeditCaretUTF16),
              preedit.selection.location == preedit.styled.length else { return nil }
        if input.operation == .shorten
            && !preedit.styled.string.unicodeScalars.elementsEqual(input.mark.text.unicodeScalars.dropLast()) {
            return nil
        }
        return (preedit.at(input.mark.range), input.original)
    }
}

struct SelectionWritten {
    let insertion: Insertion
    let prior: UInt64
    let source: SelectionOriginal?

    var query: TQTrialQuery {
        TQTrialQuery(probe: insertion.span.range, selection: source == nil ? .exactRestored : .exactMark)
    }

    func matchesMetadata(_ fact: TQTrialObserved) -> Bool {
        guard !fact.secure, let revision = fact.revision?.uint64Value, revision != prior,
              fact.length?.intValue == insertion.length, fact.caret?.rangeValue == insertion.caret else { return false }
        return source == nil ? fact.marked?.rangeValue.length == 0 : fact.marked?.rangeValue == insertion.span.range
    }

    func matches(_ fact: TQTrialObserved) -> Bool {
        matchesMetadata(fact) && fact.text?.utf16.elementsEqual(insertion.span.text.utf16) == true
    }
}

extension State {
    mutating func beginSelectionEdit(_ key: Stroke, _ host: AnyObject,
                                     _ mark: MarkProof, _ original: SelectionOriginal) -> Action {
        guard let input = SelectionStroke(key, mark, original) else { return .consumeKey }
        return observe(nextTicket(), host, .selection(.edit(input)))
    }

    mutating func dispatchSelectionEdit(_ ticket: Ticket, _ input: SelectionStroke, _ fact: TQTrialObserved,
                                        _ session: AnyObject) -> Action {
        guard let proof = SelectionEditProof(input, fact) else { return stop() }
        return dispatch(ticket, session, .selectionEdit(proof), .key(input.key.packet, secure: false), fact)
    }

    mutating func receiveSelectionReply(_ plan: Plan, _ reply: TQTrialReply, _ host: AnyObject) -> Action? {
        switch plan.target {
        case let .selectionStart(proof): return acceptSelection(plan, proof, reply, host)
        case let .selectionEdit(proof):
            guard let (change, written) = proof.proposal(reply) else { return stop() }
            return offer(plan, host, change, then: .confirm(.selectionEdited(written)))
        default: return nil
        }
    }

    mutating func confirmSelectionEdit(_ written: SelectionWritten, _ fact: TQTrialObserved) -> Action {
        guard written.matches(fact), let revision = fact.revision?.uint64Value else { return stop() }
        if let source = written.source {
            edit?.composition = .mark(written.insertion.span, .selected(source, markRevision: revision))
        } else {
            edit?.composition = .idle
        }
        work = .ready
        return dropList()
    }
}
