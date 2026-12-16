// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import Foundation

@objc public enum TQTrialWrite: Int { case notOffered, returned, unknown }
@objc public enum TQTrialDelivery: Int { case notSent, unknown, reply }
@objc public enum TQTrialKeyIntent: Int {
    case ordinary, undo, escape, eisu, kana, backspace, candidateDown
}
@objc public enum TQTrialInputMode: Int { case hiragana, direct }

@objcMembers public final class TQTrialSegment: NSObject {
    public let text: String
    public let highlighted: Bool
    @objc(initWithText:highlighted:)
    public init(text: String, highlighted: Bool) {
        self.text = text
        self.highlighted = highlighted
    }
}

@objcMembers public final class TQTrialUndoFacts: NSObject {
    public let tag: NSNumber?
    public let callback: Bool
    public let offset: NSNumber?
    public let length: NSNumber?
    public let textResult: Bool

    @objc(initWithTag:callback:offset:length:textResult:)
    public init(tag: NSNumber?, callback: Bool, offset: NSNumber?, length: NSNumber?,
                textResult: Bool) {
        self.tag = tag
        self.callback = callback
        self.offset = offset
        self.length = length
        self.textResult = textResult
    }
}

// Preserve the Session-issued command verbatim. Mac owns the wake-up,
// not the generation, scoring or decision about its linguistic relevance.
@objcMembers public final class TQTrialCorrection: NSObject {
    public let packet: AnyObject
    public let delay: NSNumber?
    @objc(initWithPacket:delay:)
    public init(packet: AnyObject, delay: NSNumber?) {
        self.packet = packet
        self.delay = delay
    }
}

@objcMembers public final class TQTrialReply: NSObject {
    public let delivery: TQTrialDelivery
    public var received: Bool { delivery == .reply }
    public let consumed: Bool
    public let hasConsumption: Bool
    public let hasOtherEffects: Bool
    public let hasNonEditorPayload: Bool
    public let result: String?
    public let resultCursorOffset: Int
    public let preedit: [TQTrialSegment]?
    public let live: Bool
    public let preeditCaretUTF16: Int
    public let undo: TQTrialUndoFacts
    public let correction: TQTrialCorrection?
    public let correctionPending: Bool
    public let list: TQTrialList?
    public let showsEmptyComposition: Bool
    public let hasCandidateWindow: Bool
    public let activation: NSNumber?
    public let hiragana: Bool
    @objc(initReceived:consumed:hasConsumption:effects:result:offset:segments:caret:live:
          undo:correction:pending:list:empty:
          activation:hiragana:window:nonEditor:delivery:)
    public init(received: Bool, consumed: Bool, hasConsumption: Bool, hasOtherEffects: Bool, result: String?,
                resultCursorOffset: Int, preedit: [TQTrialSegment]?, preeditCaretUTF16: Int,
                live: Bool, undo: TQTrialUndoFacts, correction: TQTrialCorrection?,
                pending: Bool, list: TQTrialList?, empty: Bool, activation: NSNumber?,
                hiragana: Bool, hasCandidateWindow: Bool, hasNonEditorPayload: Bool, delivery: TQTrialDelivery) {
        self.delivery = received ? .reply : (delivery == .notSent ? .notSent : .unknown)
        self.activation = activation
        self.hiragana = hiragana
        showsEmptyComposition = empty
        self.hasCandidateWindow = hasCandidateWindow
        self.list = list
        self.correction = correction
        correctionPending = pending
        self.undo = undo
        self.hasConsumption = hasConsumption
        self.consumed = consumed
        self.hasOtherEffects = hasOtherEffects
        self.hasNonEditorPayload = hasNonEditorPayload
        self.result = result
        self.resultCursorOffset = resultCursorOffset
        self.preedit = preedit
        self.live = live
        self.preeditCaretUTF16 = preeditCaretUTF16
    }
}

@objcMembers public final class TQTrialEdit: NSObject {
    public let isCommit: Bool
    public let text: String
    public let selection: NSRange
    public let replacement: NSRange
    public let styled: NSAttributedString?
    init(commit: Bool, text: String, selection: NSRange, replacement: NSRange,
         styled: NSAttributedString? = nil) {
        isCommit = commit
        self.text = text
        self.selection = selection
        self.replacement = replacement
        self.styled = styled
    }
}

// A port's immutable identity; no ownership of the port or controller.
@objc public final class TQTrialOwner: NSObject {}

// The port can check liveness, but it cannot obtain read or write permission here.
@objc public enum TQTrialHostPhase: Int { case observation, authorizedWrite }

@objc public protocol TQTrialPort: AnyObject {
    var trialOwner: TQTrialOwner { get }
    @objc(trialOpenSession)
    func openSession() -> AnyObject?
    @objc(trialObserveHost:query:isCurrent:authorizeRead:)
    func observe(host: AnyObject, query: TQTrialQuery,
                 isCurrent: (TQTrialHostPhase) -> Bool,
                 authorizeRead: (TQTrialObserved) -> Bool) -> TQTrialObserved
    @objc(trialSend:session:secure:)
    func send(_ key: AnyObject, session: AnyObject, secure: Bool) -> TQTrialReply
    @objc(trialStartFixtureSelection:session:)
    optional func startFixtureSelection(_ text: String, session: AnyObject) -> TQTrialReply
    @objc(trialFixtureSelectionReflected)
    optional func trialFixtureSelectionReflected()
    @objc(trialPresent:ticket:)
    optional func present(_ list: TQTrialList, ticket: UInt64) -> Bool
    @objc(trialDismiss:)
    optional func dismiss(_ ticket: UInt64)
    @objc(trialCandidate:id:text:session:)
    optional func candidate(_ action: TQTrialCandidateAction, id: Int32,
                            text: String, session: AnyObject) -> TQTrialReply
    @objc(trialInputMode:session:)
    optional func inputMode(_ mode: TQTrialInputMode, session: AnyObject) -> TQTrialReply
    @objc(trialSchedule:host:delay:)
    func schedule(_ ticket: UInt64, host: AnyObject, delay: UInt32)
    @objc(trialPoll:session:)
    func poll(_ packet: AnyObject, session: AnyObject) -> TQTrialReply
    @objc(trialUndo:session:prepare:)
    func undo(_ tag: UInt64, session: AnyObject, prepare: Bool) -> TQTrialReply
    // Do not call the writer without consuming the Swift permission *after*
    // the last AppKit getter has returned. Check .authorizedWrite before the
    // setter; .observation covers metadata, not permission to read text.
    // Password never reads body or selection.
    @objc(trialOffer:host:query:isCurrent:authorizeRead:authorize:)
    func offer(_ edit: TQTrialEdit, host: AnyObject, query: TQTrialQuery,
               isCurrent: (TQTrialHostPhase) -> Bool,
               authorizeRead: (TQTrialObserved) -> Bool,
               authorize: (TQTrialObserved) -> Bool) -> TQTrialWrite
}

struct Preedit {
    let styled: NSAttributedString
    let selection: NSRange

    init?(_ segments: [TQTrialSegment], live: Bool, caret: Int) {
        let rendered = NSMutableAttributedString(string: "")
        for segment in segments {
            let focused = !live && segment.highlighted
            rendered.append(NSAttributedString(string: segment.text, attributes: [
                .underlineStyle: (focused ? NSUnderlineStyle.thick : .single).rawValue,
                .underlineColor: focused ? NSColor.textColor : NSColor.tertiaryLabelColor
            ]))
        }
        guard rendered.length > 0, caret >= 0, caret <= rendered.length else { return nil }
        styled = rendered
        selection = NSRange(location: live ? NSNotFound : caret, length: 0)
    }
    func at(_ range: NSRange) -> TQTrialEdit {
        TQTrialEdit(commit: false, text: styled.string, selection: selection, replacement: range,
                    styled: styled)
    }
}

// Each approved request produces one reply event, regardless of its wire
// format. The state machine alone decides which request is appropriate.
enum Request {
    case key(AnyObject, secure: Bool)
    case undo(UInt64, prepare: Bool)
    case poll(AnyObject), candidate(TQTrialCandidateAction, TQTrialRow)
    case switchMode(TQTrialInputMode), selectionStart(String)

    func send(to session: AnyObject, through port: TQTrialPort) -> TQTrialReply? {
        switch self {
        case let .key(packet, secure): return port.send(packet, session: session, secure: secure)
        case let .undo(tag, prepare): return port.undo(tag, session: session, prepare: prepare)
        case let .poll(packet): return port.poll(packet, session: session)
        case let .candidate(action, row):
            return port.candidate?(action, id: row.id, text: row.text, session: session)
        case let .switchMode(mode): return port.inputMode?(mode, session: session)
        case let .selectionStart(text): return port.startFixtureSelection?(text, session: session)
        }
    }
}

struct Ticket: Equatable { let value: UInt64 }
struct EditSession {
    let engine: AnyObject
    var composition: Composition = .idle
    var shown: PresentedList?
    // A pending tap cannot outlive State.retire's edit session.
    var kanaPairing = KanaPairing()
}
struct Plan {
    let ticket: Ticket
    let target: Target
}
enum Work {
    case ready
    case opening(Ticket, Stroke?)
    case observing(Ticket, Observation)
    case sending(Plan)
    case previewing(Ticket, VerifiedUndo)
    case acknowledging(Ticket, VerifiedUndo)
    case offering(Plan, TQTrialEdit, Followup)
    case writing(Ticket, TQTrialEdit, Followup)
    case presenting(PresentedList)

    func allowsRead(_ ticket: Ticket) -> Bool {
        switch self {
        case let .observing(current, _): return current == ticket
        case let .offering(plan, _, _): return plan.ticket == ticket
        default: return false
        }
    }

    func awaits(_ ticket: Ticket) -> Bool {
        if case let .sending(plan) = self { return plan.ticket == ticket }
        return false
    }
}
enum Event {
    case activate(TQTrialOwner, AnyObject), opened(Ticket, AnyObject?)
    case deactivate(TQTrialOwner, AnyObject)
    case key(TQTrialOwner, AnyObject, Stroke), hostObservation(HostObservation)
    case reply(Ticket, TQTrialReply?)
    case didWrite(Ticket, TQTrialWrite)
    case deferred(DeferredEvent)
    case selectionTap(TQTrialOwner, AnyObject, TimeInterval), selectionInterrupted(TQTrialOwner, AnyObject)
}

enum HostObservation {
    case canRead(Ticket, TQTrialObserved), observed(Ticket, TQTrialObserved), willWrite(Ticket, TQTrialObserved)
}

enum DeferredEvent {
    case sourceMode(TQTrialOwner, AnyObject, TQTrialInputMode)
    case wake(Ticket, TQTrialOwner, AnyObject)
    case candidate(Ticket, TQTrialOwner, AnyObject, Int32)
    case redraw(TQTrialOwner, AnyObject), presented(Ticket, Bool)
}
enum Action {
    case delegateKey, consumeKey, authorize, authorizeRead, prepare(Ticket), fixtureSelectionReflected
    case observe(Ticket, AnyObject, TQTrialQuery), send(Ticket, AnyObject, Request)
    case offer(Ticket, AnyObject, TQTrialEdit, TQTrialQuery)
    case schedule(Ticket, AnyObject, UInt32)
    case present(PresentedList), dismiss(Ticket)
}

struct ActiveField {
    let owner: TQTrialOwner
    let host: AnyObject
    var mode: TQTrialInputMode? = .hiragana
}

@objcMembers public final class TQTrialLifecycle: NSObject {
    private var state = State()

    private func advance(_ event: Event) -> Action {
        var next = state
        let action = next.step(event)
        state = next
        return action
    }

    @objc(activateHost:port:)
    public func activate(host: AnyObject, port: TQTrialPort) {
        _ = drive(.activate(port.trialOwner, host), port)
    }

    @objc(deactivateHost:port:)
    public func deactivate(host: AnyObject, port: TQTrialPort) {
        _ = drive(.deactivate(port.trialOwner, host), port)
    }

    @objc(wake:host:port:)
    public func wake(ticket: UInt64, host: AnyObject, port: TQTrialPort) {
        _ = drive(.deferred(.wake(Ticket(value: ticket), port.trialOwner, host)), port)
    }

    @objc(candidate:ticket:host:port:)
    public func candidate(id: Int32, ticket: UInt64, host: AnyObject, port: TQTrialPort) {
        _ = drive(.deferred(.candidate(Ticket(value: ticket), port.trialOwner, host, id)), port)
    }

    @objc(redisplayHost:port:)
    public func redisplay(host: AnyObject, port: TQTrialPort) {
        _ = drive(.deferred(.redraw(port.trialOwner, host)), port)
    }

    @objc(handleKey:code:intent:host:port:)
    public func handle(key: AnyObject, code: UInt32, intent: TQTrialKeyIntent,
                       host: AnyObject, port: TQTrialPort) -> Bool {
        drive(.key(port.trialOwner, host, Stroke(packet: key, code: code, intent: intent)), port)
    }

    @objc(selectionFixtureKanaAt:host:port:)
    public func selectionFixtureKana(at time: TimeInterval, host: AnyObject, port: TQTrialPort) -> Bool {
        drive(.selectionTap(port.trialOwner, host, time), port)
    }

    @objc(interruptFixtureSelectionHost:port:)
    public func interruptFixtureSelection(host: AnyObject, port: TQTrialPort) {
        _ = drive(.selectionInterrupted(port.trialOwner, host), port)
    }

    @objc(inputSourceModeIdentifier:host:port:)
    public func inputSourceMode(identifier: String, host: AnyObject, port: TQTrialPort) {
        guard let requested = TQTrialInputMode(sourceIdentifier: identifier) else { return }
        _ = drive(.deferred(.sourceMode(port.trialOwner, host, requested)), port)
    }

    private func isCurrent(_ phase: TQTrialHostPhase, _ ticket: Ticket,
                           _ owner: TQTrialOwner, _ host: AnyObject) -> Bool {
        guard state.owns(owner, host) else { return false }
        switch phase {
        case .observation: return state.work.allowsRead(ticket)
        case .authorizedWrite:
            guard case let .writing(current, _, _) = state.work else { return false }
            return current == ticket
        }
    }

    private func canRead(_ ticket: Ticket, _ fact: TQTrialObserved) -> Bool {
        if case .authorizeRead = advance(.hostObservation(.canRead(ticket, fact))) { return true }
        return false
    }

    private func completePresentation(_ action: Action, _ port: TQTrialPort) -> Action? {
        switch action {
        case let .present(shown):
            let drew = port.present?(shown.list, ticket: shown.ticket.value) ?? false
            return advance(.deferred(.presented(shown.ticket, drew)))
        case let .dismiss(ticket):
            port.dismiss?(ticket.value)
            return .consumeKey
        case .fixtureSelectionReflected:
            port.trialFixtureSelectionReflected?()
            return .consumeKey
        case let .schedule(ticket, host, delay):
            port.schedule(ticket.value, host: host, delay: delay)
            return .consumeKey
        default: return nil
        }
    }

    private func drive(_ event: Event, _ port: TQTrialPort) -> Bool {
        var action = advance(event)
        while true {
            switch action {
            case .delegateKey: return false
            case .consumeKey: return true
            case let .prepare(ticket):
                action = advance(.opened(ticket, port.openSession()))
            case let .observe(ticket, host, query):
                let owner = port.trialOwner
                let fact = port.observe(host: host, query: query,
                                        isCurrent: { phase in
                                            phase == .observation && self.isCurrent(phase, ticket, owner, host)
                                        },
                                        authorizeRead: { self.canRead(ticket, $0) })
                action = advance(.hostObservation(.observed(ticket, fact)))
            case let .send(ticket, session, request):
                action = advance(.reply(ticket, request.send(to: session, through: port)))
            case let .offer(ticket, host, change, query):
                let owner = port.trialOwner
                let outcome = port.offer(change, host: host, query: query,
                                         isCurrent: { self.isCurrent($0, ticket, owner, host) },
                                         authorizeRead: { self.canRead(ticket, $0) },
                                         authorize: { fact in
                    if case .authorize = self.advance(.hostObservation(.willWrite(ticket, fact))) { return true }
                    return false
                })
                action = advance(.didWrite(ticket, outcome))
            default:
                guard let next = completePresentation(action, port) else {
                    preconditionFailure("Unexpected nested authorization")
                }
                action = next
            }
        }
    }
}
