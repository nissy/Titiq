// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import TitiqBridge

// What a read of an exact range gave. contradicted: the application named
// another range for its text (TitiqReadAnswerContradicted), so the field is
// not as the caller assumed: like a change during the read, it may neither
// vouch for the range nor let the caller fall back to what it showed before.
enum TextRead: Equatable {
    case text(String)
    case unreadable
    case contradicted

    var string: String? {
        if case .text(let value) = self { return value }
        return nil
    }
}

extension HostAdapter {
    // The one way to read a mark. Chrome answers from a copy of its text that
    // has no mark in it, and the length 0: what it answers there stands after
    // the mark. In such a field only text that is ours says anything, and
    // another is no answer (#478).
    static func readMark(_ client: AnyObject, range: DocumentRange, text: String, knownLength: Int? = nil,
                         stable: () -> Bool) -> TextRead {
        let read = readText(client, range: range, text: text, knownLength: knownLength, stable: stable)
        guard let actual = read.string, !actual.utf16.elementsEqual(text.utf16), stable() else { return read }
        let silent = hidesLength(client)
        return stable() && !silent ? read : .unreadable
    }

    // The field answers the length 0 while it shows a mark: it does not speak
    // of its whole text, and the places it reports may be copies too.
    static func hidesLength(_ client: AnyObject) -> Bool { TitiqDocumentLength(client) == 0 }

    // Whether the write that ends a mark names its place. Where the length is
    // hidden the place may be a copy, and naming it would take the text next to
    // the mark. One the application may have ended is named all the same: over
    // the word it finished, or else that would stand twice. A doubt alone does
    // not name a word written once: until then Chrome reports its caret from
    // the old copy too, and nothing tells that the place is another's.
    static func names(_ query: RecoveryQuery, _ client: AnyObject) -> Bool {
        let mark = query.mark
        return query.namedOnly || mark.left || (mark.anchoring == .doubted && mark.wordStart != .written)
            || !hidesLength(client)
    }

    // Known read limits are useful when an Undo restores a longer reading
    // than the committed spelling. Check stability after *every* host call.
    static func readText(_ client: AnyObject, range: DocumentRange, text: String? = nil,
                         knownLength: Int? = nil, stable: () -> Bool) -> TextRead {
        guard stable() else { return .unreadable }
        if case .finished(let read) = readOnce(client, range.native, stable: stable) { return read }
        guard let limit = knownLength, limit > 0, limit < range.length,
              let text, text.utf16.count == range.length else { return .unreadable }
        return readPieces(client, range: range, text: text, limit: limit, stable: stable)
    }

    private enum ReadAttempt {
        case finished(TextRead), noText
    }

    // One read of exactly this range. Only a steady field that returned no
    // usable text for it (noText) may be read in pieces. A usable text of
    // another length is unreadable, and is not read in pieces.
    private static func readOnce(_ client: AnyObject, _ range: NSRange, stable: () -> Bool) -> ReadAttempt {
        var answer = TitiqReadAnswer.unanswered
        let actual = TitiqReadText(client, range, false, &answer)
        // A contradiction stands even if the field then changes or cannot
        // be read: it must not turn into an unreadable text.
        let steady = stable()
        if answer == .contradicted { return .finished(.contradicted) }
        guard steady else { return .finished(.unreadable) }
        guard let actual else { return .noText }
        return .finished(actual.utf16.count == range.length ? .text(actual) : .unreadable)
    }

    // A field that gave no usable text for the whole range is read in pieces of
    // the length it is known to answer, never splitting a surrogate pair.
    private static func readPieces(_ client: AnyObject, range: DocumentRange, text: String, limit: Int,
                                   stable: () -> Bool) -> TextRead {
        let units = Array(text.utf16)
        var parts = ""
        var start = 0
        while start < range.length {
            var end = start + min(limit, range.length - start)
            if end < range.length, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
            guard end > start, stable() else { return .unreadable }
            let slice = NSRange(location: range.location + start, length: end - start)
            guard case .finished(let read) = readOnce(client, slice, stable: stable) else { return .unreadable }
            guard let part = read.string else { return read }
            parts += part
            start = end
        }
        return .text(parts)
    }
}
