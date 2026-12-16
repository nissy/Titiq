// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import Foundation

@objc public enum TQTrialListCategory: Int { case other, suggestion, conversion }
@objc public enum TQTrialCandidateAction: Int { case submit, select }

@objcMembers public final class TQTrialRow: NSObject {
    public let id: Int32
    public let text: String

    @objc(initWithID:text:)
    public init(id: Int32, text: String) { self.id = id; self.text = text }
}

@objcMembers public final class TQTrialList: NSObject {
    public let rows: [TQTrialRow]
    public let packet: AnyObject
    public let category: TQTrialListCategory
    public var suggestion: Bool { category == .suggestion }
    public let focused: Bool
    public let displayOnly: Bool

    @objc(initWithRows:packet:category:focused:)
    public convenience init(rows: [TQTrialRow], packet: AnyObject, category: TQTrialListCategory, focused: Bool) {
        self.init(rows: rows, packet: packet, category: category, focused: focused, displayOnly: false)
    }

    @objc(initWithRows:packet:category:focused:displayOnly:)
    public init(rows: [TQTrialRow], packet: AnyObject, category: TQTrialListCategory,
                focused: Bool, displayOnly: Bool) {
        self.rows = rows
        self.packet = packet
        self.category = category
        self.focused = focused
        self.displayOnly = displayOnly
    }
}

extension TQTrialList {
    var isFocusedConversion: Bool { category == .conversion && focused && !rows.isEmpty }

    func listing(segments: Int) -> CandidateListing? {
        if category == .suggestion && !focused && !rows.isEmpty {
            return CandidateListing(view: self, action: displayOnly ? nil : .submit)
        }
        guard !displayOnly, isFocusedConversion, segments > 0 else { return nil }
        // A focused row identifies only one segment. Rendering the complete
        // list does not authorize selecting a row into a multi-segment edit.
        return CandidateListing(view: self, action: segments == 1 ? .select : nil)
    }
}

struct CandidateListing {
    let view: TQTrialList
    let action: TQTrialCandidateAction?
}

struct PresentedList {
    let ticket: Ticket
    let listing: CandidateListing
    let proof: MarkProof

    var list: TQTrialList { listing.view }

    func row(_ id: Int32) -> TQTrialRow? {
        let matches = list.rows.filter { $0.id == id }
        return matches.count == 1 ? matches.first : nil
    }
}

enum Presentation {
    case first(Mark, Origin, CandidateListing)
    case redraw(PresentedList)
}

// Freeze the verified list and all of its UI effects against one State.
extension State {
    mutating func preparePresentation(_ intent: Presentation, _ fact: TQTrialObserved) -> Action {
        let shown: PresentedList
        switch intent {
        case let .first(mark, origin, listing):
            guard mark.reflected(fact) else { return stop() }
            edit?.composition = .mark(mark, origin)
            guard let revision = fact.revision else {
                work = .ready
                return dropList()
            }
            shown = PresentedList(ticket: nextTicket(), listing: listing,
                                  proof: MarkProof(mark: mark, revision: revision.uint64Value))
        case let .redraw(previous):
            guard previous.proof.matches(fact) else { return stop() }
            shown = previous
        }
        edit?.shown = nil
        work = .presenting(shown)
        return .present(shown)
    }

    mutating func presented(_ ticket: Ticket, _ drew: Bool) -> Action {
        guard case let .presenting(shown) = work, shown.ticket == ticket else { return .consumeKey }
        if drew { edit?.shown = shown }
        work = .ready
        return .consumeKey
    }

    mutating func redraw(_ owner: TQTrialOwner, _ host: AnyObject) -> Action {
        guard case .ready = work, owns(owner, host), let shown = edit?.shown else { return .consumeKey }
        return observe(nextTicket(), host, .presentation(.redraw(shown)))
    }

    mutating func navigateCandidates(_ key: Stroke, _ host: AnyObject) -> Action {
        guard let shown = edit?.shown, shown.list.isFocusedConversion else { return .delegateKey }
        let request = Request.key(key.packet, secure: false)
        let target = Target.navigate(shown.proof)
        return observe(nextTicket(), host, .command(.targeted(target, request)))
    }

    mutating func click(_ ticket: Ticket, _ owner: TQTrialOwner, _ host: AnyObject, _ id: Int32) -> Action {
        guard case .ready = work, owns(owner, host), let shown = edit?.shown,
              shown.ticket == ticket, let action = shown.listing.action,
              let row = shown.row(id) else { return .consumeKey }
        let target = Target.candidate(shown.proof, action, row.text)
        return observe(nextTicket(), host, .command(.targeted(target, .candidate(action, row))))
    }
}
