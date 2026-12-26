// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// A new character, unlike a retry, can target an independently selected
// range outside an unresolved mark. A zero-length selection is a valid caret.
struct TypingTarget: Sendable {
    let range: DocumentRange
    // What the field reports as selected while the place is named: the place
    // itself, or a word it keeps selected before it (#435).
    let selection: DocumentRange
    let text: String
    let report: ObservedRange

    init(range: DocumentRange, selection: DocumentRange? = nil, text: String, report: ObservedRange) {
        self.range = range
        self.selection = selection ?? range
        self.text = text
        self.report = report
    }

    func reported(_ report: ObservedRange) -> TypingTarget {
        TypingTarget(range: range, selection: selection, text: text, report: report)
    }
}

struct RecoveryQuery: Sendable {
    let mark: Mark
    let protection: Protection
    let selection: DocumentRange?
    let interrupted: Bool
    let typing: Bool
    // The key replaces the mark or the selection by itself.
    let replacing: Bool
    // A key was already stopped for this mark: this one settles it or leaves.
    let last: Bool
    let initialReport: ObservedRange
    // Only a write that names its place: one without goes to the caret where
    // the application had finished the word (#478).
    var namedOnly = false
}

extension RecoveryQuery {
    func scene(_ report: ObservedRange) -> MarkScene {
        MarkScene(protection: protection, report: report, selection: selection, interrupted: interrupted,
                  last: last, sight: .nothing)
    }
}

// The text a recovery write replaces, as it was last read. The application
// may change it after that check, so the write reads it again. This is kept
// apart from the write target: an implicit mark replacement checks it too.
struct HeldText: Sendable {
    let range: DocumentRange
    let text: String
    let knownLength: Int?
    // The field did not answer its text when the write was decided: only an
    // answer that differs refuses the write.
    var withheld = false
}

enum RecoveryWrite: Sendable {
    case finish(Observation, held: HeldText?, refused: Bool = false)
    case preserve(SplitTyping)
    case insert(SplitTyping)
    case endProtected(DocumentRange)
    case typing(TypingTarget)
}

extension RecoveryWrite {
    // Whether a write ending an interrupted mark accepts a hidden report as
    // its end (EditProof.recoveryEnd); nil for a write that does not end one.
    var takesHiddenEnd: Bool? {
        switch self {
        case .finish(_, _, let refused): return !refused
        case .endProtected, .preserve, .insert: return false
        case .typing: return nil
        }
    }
}

enum RecoveryResult: Sendable {
    case ended(ObservedRange)
    case commit(String, replacing: DocumentRange?, held: HeldText?, observed: Observation)
    case endProtected(DocumentRange)
    case typing(TypingTarget)
    case unresolved
    case interrupted
    case released
}
