// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// What Titiq may rely on for the place of a mark (#435, #477). Only a
// reported place can be named by a write.
enum MarkPlace {
    case reported(DocumentRange)
    case unknown(Unplaced)
    // The field contradicted its own report (MarkSight), or still reported a
    // mark it had finished when this one began (#504). Nothing it reports
    // is compared or named: a write goes over the mark it has, and a word
    // that must end is committed so once.
    case unreliable(ReportedSpan, Unplaced)

    // A mark without a place to name: what the application reports may be its
    // caret, so only the length can be compared and no place is named. A
    // write then touches what the user's own key would replace, the mark or
    // else the selection. It is tried once: an application that keeps
    // reporting the mark would repeat the text at each key, and no key may be
    // held for it (#239, #401).
    enum Unplaced { case never, once, spent }

    var range: DocumentRange? {
        if case .reported(let range) = self { return range }
        return nil
    }

    var unplaced: Unplaced {
        switch self {
        case .reported: return .never
        case .unknown(let state), .unreliable(_, let state): return state
        }
    }

    var isUnreliable: Bool { if case .unreliable = self { true } else { false } }

    // What a mark written over this one without a place starts with.
    func carried(to length: Int) -> MarkPlace {
        if case .unreliable(let span, let state) = self { return .unreliable(span.resized(to: length), state) }
        return .unknown(unplaced)
    }

    var spent: MarkPlace {
        switch self {
        case .unknown(.once): return .unknown(.spent)
        case .unreliable(let span, .once): return .unreliable(span, .spent)
        case .reported, .unknown, .unreliable: return self
        }
    }
}
