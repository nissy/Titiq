// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// Expose just the selectors IMK actually calls. This exercises the SDK
// boundary without registering an IME or reading the user's document.
@MainActor
final class ProofClient: NSObject {
    var bundle = "test.field"
    private(set) var bundleReads = 0
    var windowReads = 0
    @objc var bundleIdentifier: String {
        bundleReads += 1
        return bundle
    }

    // An unprotected field, never the system's state: results do not depend
    // on the Secure Input of the machine running the tests (#275).
    func preparedHost() throws -> HostAdapter {
        HostAdapter(capabilities: try #require(HostAdapter.capabilities(self))) { false }
    }

    var document = "前日本後"
    var selection = NSRange(location: 3, length: 0)
    var mark = NSRange(location: NSNotFound, length: 0)
    // IMK reports can lag behind the actual document used by an implicit edit.
    var reportedDocument: String?
    var reportedMark: NSRange?
    var lastMark: NSAttributedString?
    var lastCursor: NSRange?
    private(set) var characterAttributeReads = 0
    var commits = 0
    var limit = Int.max
    var selectionReads = 0
    var reads: [NSRange] = []
    var writes = 0
    var onRead: (() -> Void)?
    var onSelection: (() -> Void)?
    var onLength: (() -> Void)?
    var reportedLength: UInt?
    var onWrite: (() -> Void)?

    private(set) var supportReads = 0
    @objc func supportsProperty(_ tag: UInt32) -> Bool {
        supportReads += 1
        return true
    }
    @objc func markedRange() -> NSRange { reportedMark ?? mark }
    @objc(attributesForCharacterIndex:lineHeightRectangle:)
    func attributes(_ index: Int32, lineHeightRectangle: UnsafeMutablePointer<NSRect>?) -> NSDictionary? {
        characterAttributeReads += 1
        return nil
    }
    @objc func length() -> UInt {
        onLength?()
        return reportedLength ?? UInt(document.utf16.count)
    }
    @objc func selectedRange() -> NSRange {
        selectionReads += 1
        onSelection?()
        return selection
    }

    // The range the application names for its answer: the request unless
    // set; nil leaves it unset.
    var answeredRange: ((NSRange) -> NSRange?)?
    // The text it returns instead of the document's, if set.
    var answeredText: String?
    // A read it answers with no text and the range {0, 0}, as Chrome does
    // for a mark it shows but cannot read (#435).
    var withholds: ((NSRange) -> Bool)?

    @objc(stringFromRange:actualRange:)
    func read(_ range: NSRange, actualRange: NSRangePointer?) -> String? {
        reads.append(range)
        onRead?()
        if withholds?(range) == true {
            actualRange?.pointee = NSRange(location: 0, length: 0)
            return nil
        }
        let reported = reportedDocument ?? document
        guard range.length <= limit, NSMaxRange(range) <= reported.utf16.count else { return nil }
        guard let answered = answeredRange.map({ $0(range) }) ?? range else {
            return answeredText ?? (reported as NSString).substring(with: range)
        }
        actualRange?.pointee = answered
        if let answeredText { return answeredText }
        // A part of the request comes back as that part's text.
        let inside = answered.location >= range.location && NSMaxRange(answered) <= NSMaxRange(range)
        return (reported as NSString).substring(with: inside ? answered : range)
    }

    @objc(setMarkedText:selectionRange:replacementRange:)
    func write(_ value: NSAttributedString, cursor: NSRange, replacement: NSRange) {
        writes += 1
        lastMark = value
        lastCursor = cursor
        let implicit = mark.location != NSNotFound && mark.length > 0 ? mark : selection
        let target = replacement.location == NSNotFound ? implicit : replacement
        document = (document as NSString).replacingCharacters(in: target, with: value.string)
        mark = NSRange(location: target.location, length: value.length)
        let offset = cursor.location == NSNotFound ? value.length : cursor.location
        selection = NSRange(location: target.location + offset, length: cursor.length)
        onWrite?()
    }

    @objc(insertText:replacementRange:)
    func commit(_ text: String, replacement: NSRange) {
        commits += 1
        writes += 1
        let implicit = mark.location != NSNotFound && mark.length > 0 ? mark : selection
        let target = replacement.location == NSNotFound ? implicit : replacement
        document = (document as NSString).replacingCharacters(in: target, with: text)
        mark = NSRange(location: NSNotFound, length: 0)
        selection = NSRange(location: target.location + text.utf16.count, length: 0)
        onWrite?()
    }
}
