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
    // recorded, the rule is not EditProof.identifies: for a mark at this very
    // range it takes only the caret at its end, the whole range or that
    // recorded caret, even one outside the range, where identifies takes any
    // selection inside the range and none outside. An Undo preview asks
    // identifies only about an offset mark; at its place it reads no
    // selection. Neither rule contains the other, so they stay apart (#360).
    func identified(_ actual: DocumentRange, selection: DocumentRange) -> Bool {
        guard let previousCaret else {
            return EditProof.identifies(range, mark: actual, selection: selection, previousCaret: nil)
        }
        let settled = actual == range && selection.location == range.end && selection.length == 0
        return settled || selection == range || selection == previousCaret
    }
}

// What a mark whose text the field withholds can still prove (#435). Some
// fields (Chrome) never return the text of a mark they show. Its place alone
// may accept a mark this same call just wrote there: that writes nothing
// more. A write over the mark, or one that ends it, needs its text, except
// in a silent field or at the last key (HeldText.withheld).
//
// A silent field (Chrome while a mark shows) answers neither the text nor
// the length of its document: no later key could prove more. Its mark is
// taken where it was written, with the selection still inside (#435). One
// that answers a length may only be unreadable for now, and must prove it.
enum WithheldText { case unproven, acceptsWrittenPlace, acceptsSilentField }
