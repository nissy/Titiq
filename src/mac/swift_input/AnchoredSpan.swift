// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// Where a mark was last proven and what it showed: what a later check of the
// same mark compares against. The protection it is checked under is passed
// apart; HeldText, the text a write reads again, is a different fact (#360).
struct AnchoredSpan: Sendable {
    let range: DocumentRange
    let text: String
    let knownLength: Int?
    let previousCaret: DocumentRange?

    init(range: DocumentRange, text: String, knownLength: Int? = nil, previousCaret: DocumentRange? = nil) {
        self.range = range
        self.text = text
        self.knownLength = knownLength
        self.previousCaret = previousCaret
    }

    // A mark not at this range is the same mark only where its length is the
    // same and it starts at the caret it last left, or at this range's end
    // when no caret was recorded.
    func placed(_ actual: DocumentRange) -> Bool {
        actual == range || (actual.length == range.length
                            && actual.location == (previousCaret?.location ?? range.end))
    }

    // The selection read next to that mark still identifies it. With a caret
    // recorded this is stricter than EditProof.identifies, which an Undo
    // preview uses right after it was written: a mark at this very range
    // needs the caret at its end, the whole range or that caret, not just
    // any selection inside it. So the two rules stay apart (#360).
    func identified(_ actual: DocumentRange, selection: DocumentRange) -> Bool {
        guard let previousCaret else {
            return EditProof.identifies(range, mark: actual, selection: selection, previousCaret: nil)
        }
        let settled = actual == range && selection.location == range.end && selection.length == 0
        return settled || selection == range || selection == previousCaret
    }
}
