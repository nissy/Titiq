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

    @objc(initWithRows:packet:category:focused:)
    public init(rows: [TQTrialRow], packet: AnyObject, category: TQTrialListCategory, focused: Bool) {
        self.rows = rows
        self.packet = packet
        self.category = category
        self.focused = focused
    }
}

extension TQTrialList {
    func action(segments: Int) -> TQTrialCandidateAction? {
        guard !rows.isEmpty else { return nil }
        switch (category, focused) {
        case (.suggestion, false): return .submit
        case (.conversion, true) where segments == 1: return .select
        default: return nil
        }
    }
}

struct CandidateListing {
    let view: TQTrialList
    let action: TQTrialCandidateAction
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
