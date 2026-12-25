// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import TitiqSplitMark

// How a mark that no longer simply goes on is ended (#435, #477): whether
// Titiq writes its word, and whether that write names a place. The first key
// after an absence, a mark without a place and the last key for a mark ask
// it. Decided elsewhere, and only where this says named: what is proven at
// the place (Interrupted.swift, Mark.stands), a reported mark under
// protection (resolveProtectedMark), and one in a field whose selection is
// not asked for, as in Office (settleWhereWritten). A mode change writes
// nothing for a mark that was left (KeyRouting.swift).
enum MarkEnding {
    // Over the reported range, once what stands there is proven.
    case named
    // Over the mark the application has, without naming a place.
    case overMark
    // Nothing is written now, and the record stays. elsewhere: the caret is
    // not at the mark, so the key may not reach the application either.
    case held, elsewhere
    // The application finished the word while the user was away: nothing is
    // written, and the key in its place only lets the mark go.
    case released
}

// What the field showed of the mark that is to end.
struct MarkScene {
    let protection: Protection
    let report: ObservedRange
    let selection: DocumentRange?
    // The edit was cut short, rather than only its answer lost.
    let interrupted: Bool
    // A key was already stopped for it (Core.isLast).
    let last: Bool
    let sight: MarkSight
}

extension Mark {
    func ending(in scene: MarkScene) -> MarkEnding {
        if left, endedAway(scene.sight, scene.protection) { return .released }
        switch place {
        case .reported: return .named
        case .unknown(.once): return unplacedEnding(scene)
        case .unreliable(let seen, .once): return contradictedEnding(seen, scene)
        case .unknown, .unreliable: return .held
        }
    }

    // A mark whose place was not kept is written to after an absence only if
    // it was seen with its selection meanwhile, or if the field answers its
    // length: its report is still compared then, as is one that protection
    // alone hid (#401).
    private func endedAway(_ sight: MarkSight, _ protection: Protection) -> Bool {
        switch place {
        case .unreliable: return true
        case .unknown: return silentField && (protection == .protected || absence != .kept)
        case .reported:
            return switch sight {
            case .unanswered: absence != .kept
            case .anotherText: absence == .lost
            case .nothing, .contradicted, .located, .selected, .unselected: false
            }
        }
    }

    // What the application reports may be its caret: only the length is
    // compared. The selection must be where the word was typed, or else, if
    // that was not seen, in the report; the last key for the mark goes
    // without this second one, as the report itself may be the wrong one.
    private func unplacedEnding(_ scene: MarkScene) -> MarkEnding {
        guard case .value(let span) = scene.report else {
            // Only an uninterrupted edit in an ordinary field goes on with a
            // hidden report: nothing has ended its mark.
            let goesOn = scene.protection == .normal && !scene.interrupted && (scene.selection?.length ?? 0) == 0
            return goesOn ? .overMark : .held
        }
        if let selection = scene.selection {
            let inside = selection.location >= span.location && selection.end <= span.end
            guard silentField ? holds(selection) ?? (inside || scene.last) : inside || scene.last
            else { return .elsewhere }
        }
        return span.length == text.utf16.count ? .overMark : .held
    }

    // The place reported is wrong, but the selection is real: it must still
    // be inside the word, where its caret placed it before.
    private func contradictedEnding(_ seen: ReportedSpan, _ scene: MarkScene) -> MarkEnding {
        guard case .value(let span) = scene.report, span.length == text.utf16.count else { return .held }
        if scene.protection == .protected {
            return anchoring != .doubted && seen.matches(scene.report) ? .overMark : .held
        }
        guard let selection = scene.selection, holds(selection) ?? true else { return .elsewhere }
        return .overMark
    }
}

extension HostAdapter {
    // The application can end the word while its key waits for the converter.
    // With no place to compare, as in Office, writing it then would type it
    // twice. Nil: nothing says so (EditProof.recoveryEnd). Both NSNotFound say
    // it only if this key found a mark that has a length.
    func endedMeanwhile(_ query: RecoveryQuery, client: AnyObject, current: () -> Bool) -> RecoveryResult? {
        var shown = false
        if case .value(let first) = query.initialReport { shown = first.length > 0 }
        var first: NSRange?
        while true {
            let raw = Self.queryMark(client)
            guard current() else { return .interrupted }
            guard let raw else { return .unresolved }
            switch EditProof.recoveryEnd(raw, takesHidden: shown, after: first) {
            case .ended: return .ended(.absent)
            case .askAgain where TitiqSplitReport(raw) == .hidden: first = raw
            case .askAgain, .open: return nil
            }
        }
    }
}
