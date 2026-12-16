// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import Foundation

@objc public enum TQTrialSelectionRead: Int { case none, metadata, exactSelection, exactMark, exactRestored }

// Metadata authority never authorizes a document substring.
@objc public enum TQTrialReadPurpose: Int { case ordinary, selectionMetadata, selectionBody }

@objcMembers public final class TQTrialObserved: NSObject {
    public let host: AnyObject?
    public let secure: Bool
    public let marked: NSValue?
    public let text: String?
    public let length: NSNumber?
    public let caret: NSValue?
    public let revision: NSNumber?
    public let readPurpose: TQTrialReadPurpose

    @objc(initWithHost:secure:marked:text:caret:length:revision:)
    public convenience init(host: AnyObject?, secure: Bool, marked: NSValue?, text: String?,
                            caret: NSValue?, length: NSNumber?, revision: NSNumber?) {
        self.init(host: host, secure: secure, marked: marked, text: text,
                  caret: caret, length: length, revision: revision, readPurpose: .ordinary)
    }

    @objc(initWithHost:secure:marked:text:caret:length:revision:readPurpose:)
    public init(host: AnyObject?, secure: Bool, marked: NSValue?, text: String?,
                caret: NSValue?, length: NSNumber?, revision: NSNumber?, readPurpose: TQTrialReadPurpose) {
        self.readPurpose = readPurpose
        self.host = host
        self.secure = secure
        self.marked = marked
        self.text = text
        self.length = length
        self.caret = caret
        self.revision = revision
    }
}

// Read only the evidence this operation needs. The same query is usable
// during observation and again immediately before a host write.
@objcMembers public final class TQTrialQuery: NSObject {
    public let probe: NSValue?
    public let needsLength: Bool
    public let needsCaret: Bool
    public let selection: TQTrialSelectionRead

    init(probe: NSRange? = nil, needsLength: Bool = false, needsCaret: Bool = false,
         selection: TQTrialSelectionRead = .none) {
        self.selection = selection
        self.needsCaret = needsCaret
        self.probe = probe.map { NSValue(range: $0) }
        self.needsLength = probe != nil || needsLength
    }
}

// Metadata only: this can be observed before a selection body is authorized.
struct SelectionStartAnchor: Equatable {
    let range: NSRange
    let length: Int
    let revision: UInt64

    init?(_ fact: TQTrialObserved) {
        guard !fact.secure, fact.marked?.rangeValue.length == 0,
              let range = fact.caret?.rangeValue, let length = fact.length?.intValue,
              let revision = fact.revision?.uint64Value,
              range.location != NSNotFound, range.location >= 0, range.length > 0,
              range.location <= length, range.length <= length - range.location else { return nil }
        self.range = range
        self.length = length
        self.revision = revision
    }

    func matches(_ fact: TQTrialObserved) -> Bool {
        SelectionStartAnchor(fact) == self
    }
}

// Construct only after the same ticket authorized an exact selected-span
// read and the port re-observed the same selection after its getter returned.
struct SelectionStart {
    let anchor: SelectionStartAnchor
    let text: String

    init?(_ anchor: SelectionStartAnchor, _ fact: TQTrialObserved) {
        guard anchor.matches(fact), let text = fact.text,
              text.utf16.count == anchor.range.length else { return nil }
        self.anchor = anchor
        self.text = text
    }

    func matches(_ fact: TQTrialObserved) -> Bool {
        anchor.matches(fact) && fact.text?.utf16.elementsEqual(text.utf16) == true
    }

    // The raw port still has to reject packet fields which are not projected
    // by TQTrialReply. This checks the editor facts, not the byte envelope.
    func preview(_ reply: TQTrialReply) -> Preedit? {
        guard reply.received, reply.hasConsumption, reply.consumed, !reply.live,
              reply.hasRegularPayload, !reply.hasNonEditorPayload, !reply.hasCandidateWindow,
              reply.list == nil, reply.result == nil, reply.undo.tag == nil,
              let segments = reply.preedit,
              let mark = Preedit(segments, live: false, caret: reply.preeditCaretUTF16),
              mark.styled.string.utf16.elementsEqual(text.utf16) else { return nil }
        return mark
    }

    // A void writer returning, or just an incremented host version, cannot
    // establish that the selection became the actual mark for a later key.
    func reflectedMetadata(_ fact: TQTrialObserved, preview: Preedit) -> Bool {
        let offset = preview.selection.location
        guard !fact.secure, let revision = fact.revision?.uint64Value, revision != anchor.revision,
              offset >= 0, offset <= anchor.range.length, preview.selection.length == 0 else { return false }
        let caret = NSRange(location: anchor.range.location + offset, length: 0)
        return fact.marked?.rangeValue == anchor.range && fact.length?.intValue == anchor.length &&
            fact.caret?.rangeValue == caret
    }

    func reflected(_ fact: TQTrialObserved, preview: Preedit) -> Bool {
        reflectedMetadata(fact, preview: preview) && fact.text?.utf16.elementsEqual(text.utf16) == true
    }
}

// One pending physical down, attached to the edit session. The caller
// delivers other keys and clicks as interruptions, not source-mode requests.
struct KanaPairing {
    private struct Press {
        let time: TimeInterval
        let selection: SelectionStartAnchor
    }

    private var first: Press?

    mutating func interrupt() {
        first = nil
    }

    mutating func keyDown(at time: TimeInterval, selection: SelectionStartAnchor?) -> Bool {
        guard time.isFinite, time >= 0, let selection else {
            interrupt()
            return false
        }
        if let first, first.selection == selection, (0..<0.5).contains(time - first.time) {
            // Spend the pair before a getter or a send can reenter the controller.
            interrupt()
            return true
        }
        first = Press(time: time, selection: selection)
        return false
    }
}

enum ObservedRequest {
    case editor(EditorCommand), selection(SelectionObservation)

    var query: TQTrialQuery {
        switch self {
        case let .editor(command): return command.query
        case let .selection(purpose): return purpose.query
        }
    }
}

enum SelectionObservation {
    case tap(TimeInterval)
    case exact(SelectionStartAnchor), edit(SelectionStroke)

    var query: TQTrialQuery {
        switch self {
        case .tap: return TQTrialQuery(selection: .metadata)
        case let .exact(anchor): return TQTrialQuery(probe: anchor.range, selection: .exactSelection)
        case let .edit(input): return input.query
        }
    }
}

enum SelectionPhase { case observingTap, mayHaveSent }

extension Work {
    var selectionPhase: SelectionPhase? {
        switch self {
        case .observing(_, .request(.selection)): return .observingTap
        case let .sending(plan), let .offering(plan, _, _):
            switch plan.target {
            case .selectionStart, .selectionEdit: return .mayHaveSent
            default: break
            }
        case .writing(_, _, .confirm(.selectionStarted)), .writing(_, _, .confirm(.selectionEdited)),
             .observing(_, .confirm(.selectionStarted)), .observing(_, .confirm(.selectionEdited)):
            return .mayHaveSent
        default: break
        }
        return nil
    }

    // The caller already verified the current host and the observing/offering ticket.
    func selectionRead(_ fact: TQTrialObserved) -> Bool? {
        switch self {
        case .observing(_, .request(.selection(.tap))): return false
        case let .observing(_, .request(.selection(.exact(anchor)))): return anchor.matches(fact)
        case let .observing(_, .request(.selection(.edit(input)))): return input.matchesMetadata(fact)
        case let .offering(plan, _, _):
            switch plan.target {
            case let .selectionStart(proof): return proof.anchor.matches(fact)
            case let .selectionEdit(proof): return proof.matchesMetadata(fact)
            default: break
            }
        case let .observing(_, .confirm(.selectionStarted(proof, preview))):
            return proof.reflectedMetadata(fact, preview: preview)
        case let .observing(_, .confirm(.selectionEdited(written))): return written.matchesMetadata(fact)
        default: break
        }
        return nil
    }
}

extension State {
    mutating func beginSelectionTap(_ owner: TQTrialOwner, _ host: AnyObject, _ time: TimeInterval) -> Action {
        guard owns(owner, host) else { return .delegateKey }
        // A reentrant Kana neither cancels nor advances the admitted pair.
        guard case .ready = work else { return .consumeKey }
        guard active?.mode == .hiragana, case let edit? = edit,
              case .idle = edit.composition, edit.shown == nil else { return .consumeKey }
        return observe(nextTicket(), host, .selection(.tap(time)))
    }

    mutating func interruptSelection(_ owner: TQTrialOwner, _ host: AnyObject) -> Action {
        guard owns(owner, host) else { return .consumeKey }
        edit?.kanaPairing.interrupt()
        switch work.selectionPhase {
        case .observingTap: work = .ready
        case .mayHaveSent: return stop()
        case nil: break
        }
        return .consumeKey
    }

    mutating func resolveObservedRequest(_ ticket: Ticket, _ request: ObservedRequest,
                                         _ fact: TQTrialObserved, _ field: AnyObject, _ edit: EditSession) -> Action {
        switch request {
        case let .editor(command):
            let (selected, request) = command.resolve(Target.editing(edit.composition, fact), fact)
            return dispatch(ticket, edit.engine, selected, request, fact)
        case let .selection(purpose):
            return observeSelection(ticket, purpose, fact, field, edit.engine)
        }
    }

    private mutating func observeSelection(_ ticket: Ticket, _ purpose: SelectionObservation,
                                           _ fact: TQTrialObserved, _ host: AnyObject, _ session: AnyObject) -> Action {
        switch purpose {
        case let .tap(time):
            let anchor = SelectionStartAnchor(fact)
            if edit?.kanaPairing.keyDown(at: time, selection: anchor) == true, let anchor {
                return observe(ticket, host, .selection(.exact(anchor)))
            }
        case let .exact(anchor):
            if let proof = SelectionStart(anchor, fact) {
                return dispatch(ticket, session, .selectionStart(proof), .selectionStart(proof.text), fact)
            }
        case let .edit(input):
            return dispatchSelectionEdit(ticket, input, fact, session)
        }
        work = .ready
        return .consumeKey
    }

    mutating func acceptSelection(_ plan: Plan, _ proof: SelectionStart,
                                  _ reply: TQTrialReply, _ host: AnyObject) -> Action {
        guard let preedit = proof.preview(reply) else { return stop() }
        return offer(plan, host, preedit.at(proof.anchor.range), then: .confirm(.selectionStarted(proof, preedit)))
    }

    mutating func confirmSelection(_ proof: SelectionStart, _ preview: Preedit,
                                   _ fact: TQTrialObserved) -> Action {
        guard proof.reflected(fact, preview: preview), let revision = fact.revision?.uint64Value else { return stop() }
        let source = SelectionOriginal(start: proof.anchor.range.location, text: proof.text)
        let mark = Mark(range: proof.anchor.range, text: proof.text)
        edit?.composition = .mark(mark, .selected(source, markRevision: revision))
        work = .ready
        return .fixtureSelectionReflected
    }
}
