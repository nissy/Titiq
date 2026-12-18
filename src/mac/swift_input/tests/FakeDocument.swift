// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
@testable import TitiqInput

// App-side UTF-16 model. Keep the real replacement range separate from
// the report; an implicit insertion uses the actual mark or selection.
final class FakeDocument {
    enum Error: Swift.Error { case invalidRange, unexpectedDelegation }
    private var units: [UInt16]
    var selection: Range<Int>
    var mark: Range<Int>?
    var reportedMark: ObservedRange?
    var reportedSelection: ObservedRange?
    var reportedText: String?
    var reportedLength: Int?
    var capabilities: FieldCapabilities = [.selectedRange, .surroundingText, .explicitReplacement]
    var readLimit = Int.max
    var onMarkRead: (() -> Void)?
    var onTextRead: (() -> Void)?
    private(set) var selectedRangeReads = 0
    var onSelectedRangeRead: (() -> Void)?
    var secure = false
    var readable = true
    // The range a read answers for: the request, none (nil) or another one.
    var answersRange: (DocumentRange) -> NSRange? = { $0.native }
    // A clipped read answers for the part it returns, as WebKit does.
    func answeredRange(_ span: DocumentRange) -> NSRange? {
        if clipsReads, span.end > text.utf16.count {
            return NSRange(location: span.location, length: max(0, text.utf16.count - span.location))
        }
        return answersRange(span)
    }
    var ignoresReplacement = false
    // WebKit answers a read that runs past the end with the text up to the
    // end, and one wholly past it with an empty string (TextIterator
    // resolveCharacterRange); other fakes answer nil.
    var clipsReads = false
    private(set) var selectionReads = 0
    private(set) var textReads = 0
    // What the application was told, before an implicit target is resolved.
    fileprivate(set) var lastInsertedRange: NSRange?

    init(_ text: String = "前後", selection: Range<Int> = 1..<1) {
        units = Array(text.utf16)
        self.selection = selection
    }

    var text: String { String(decoding: units, as: UTF16.self) }
    var markedText: String? { mark.map { String(decoding: units[$0], as: UTF16.self) } }

    private func range(_ span: Range<Int>) -> DocumentRange? {
        DocumentRange(location: span.lowerBound, length: span.count)
    }

    var length: Int { reportedLength ?? (reportedText ?? text).utf16.count }
    var underline: ObservedRange {
        onMarkRead?()
        return reportedMark ?? mark.flatMap(range).map(ObservedRange.value) ?? .absent
    }

    func selectedRange() -> ObservedRange {
        selectedRangeReads += 1
        onSelectedRangeRead?()
        return reportedSelection ?? range(selection).map(ObservedRange.value) ?? .unavailable
    }

    var observation: Observation {
        let protected = secure
        let report = underline
        if protected != secure { return .changed }
        if protected { return .protected(mark: report) }
        let selected = capabilities.contains(.selectedRange) ? selectedRange() : .forbidden
        return .normal(mark: report, selection: selected)
    }

    private func substring(_ span: DocumentRange) -> String? {
        let source = reportedText.map { Array($0.utf16) } ?? units
        guard readable, span.length <= readLimit else { return nil }
        if clipsReads, span.location <= source.count {
            return String(decoding: source[span.location..<min(span.end, source.count)], as: UTF16.self)
        }
        guard span.end <= source.count else { return nil }
        return String(decoding: source[span.location..<span.end], as: UTF16.self)
    }

    private(set) var readSpans: [DocumentRange] = []
    // Text read while the field was protected. Reads before protection
    // started or after it ended are the application's ordinary reads.
    private(set) var protectedReadSpans: [DocumentRange] = []
    var protectedReads: Int { protectedReadSpans.count }

    func read(_ span: DocumentRange) -> String? {
        textReads += 1
        readSpans.append(span)
        if secure { protectedReadSpans.append(span) }
        onTextRead?()
        return substring(span)
    }

    // One request for the selected text, read by the adapter or by check().
    func countSelectionRead() { selectionReads += 1 }

    // Only explicit selection reconversion may call this under protection.
    func selectedText() -> Observed<SelectedText> {
        countSelectionRead()
        guard capabilities.contains(.selectedRange) else { return .forbidden }
        guard case .value(let span) = selectedRange() else { return .unavailable }
        guard span.length > 0 else { return .absent }
        guard let text = substring(span), let value = SelectedText(range: span, text: text)
        else { return .unavailable }
        return .value(value)
    }

    func check(_ proof: Proof) -> MarkStatus {
        let protection: Protection = secure ? .protected : .normal
        switch proof {
        case .selection(let original, let expected):
            return expected == protection && selectedText() == .value(original) ? .current : .unavailable
        case .mark(let span, let text, let expected, _, _):
            guard expected == protection else { return .unavailable }
            switch underline {
            case .unavailable, .forbidden: return .unavailable
            case .absent: return .changed
            case .value(let reported) where reported != span: return .changed
            case .value: return secure ? .current : compare(span, text)
            }
        case .commit(let span, let text, let caret):
            guard !secure, selectedRange() == .value(caret) else { return .unavailable }
            return compare(span, text)
        }
    }

    private func compare(_ span: DocumentRange, _ text: String) -> MarkStatus {
        guard let actual = read(span) else { return .unavailable }
        return actual.utf16.elementsEqual(text.utf16) ? .current : .changed
    }

    func write(_ permit: consuming Permit) throws {
        try permit.call { try write($0) }
    }

    private func write(_ plan: WritePlan) throws {
        let explicit: Range<Int>?
        switch plan.target {
        case .mark(let span) where plan.verification == .anchored:
            explicit = span.location..<span.end
        case .noMark, .mark, .implicitMark: explicit = nil
        case .selection(let span): explicit = span.location..<span.end
        }
        switch plan.action {
        case .commit(let text): try replace(text, at: explicit)
        case .mark(let text, let offset):
            try replace(text, at: explicit, cursor: offset.location..<offset.end)
        }
    }

    func replace(_ text: String, at explicit: Range<Int>? = nil,
                 cursor: Range<Int>? = nil) throws {
        let implicit = mark ?? selection
        let span = ignoresReplacement ? implicit : (explicit ?? implicit)
        let count = text.utf16.count
        let relative = cursor ?? count..<count
        guard span.lowerBound >= 0, span.upperBound <= units.count,
              relative.lowerBound >= 0, relative.upperBound <= count else { throw Error.invalidRange }
        units.replaceSubrange(span, with: text.utf16)
        let start = span.lowerBound
        mark = cursor == nil || count == 0 ? nil : start..<(start + count)
        selection = (start + relative.lowerBound)..<(start + relative.upperBound)
    }

    func delegated(_ key: KeyKind, character: String) throws {
        switch key {
        case .character: try replace(character)
        case .space: try replace(" ")
        case .return: try replace("\n")
        case .escape, .unmapped: break  // The shortcut in these cases leaves the document intact.
        case .delete:
            if mark == nil, selection.isEmpty {
                let end = selection.lowerBound
                guard let last = String(decoding: units[..<end], as: UTF16.self).last else { return }
                selection = (end - last.utf16.count)..<end
            }
            try replace("")
        case .eisu, .kana, .other, .directCommand, .backslash, .shiftCharacter, .tab, .arrow:
            throw Error.unexpectedDelegation
        }
    }
}

// A fresh receiver for one synchronous SDK call. The fake host applies what
// actually crosses the ObjC boundary, not what the Core planned to send.
@MainActor
final class DocumentClient: NSObject {
    let document: FakeDocument
    var onWrite: (() throws -> Void)?
    var afterWrite: (() throws -> Void)?
    var applies = true
    private(set) var failure: Error?
    private(set) var calls = 0

    init(_ document: FakeDocument) { self.document = document }

    @objc var bundleIdentifier: String {
        if !document.capabilities.contains(.selectedRange) { return "com.microsoft.Word" }
        return document.capabilities.contains(.surroundingText) ? "test.field" : "com.evernote.Evernote"
    }

    @objc func supportsProperty(_ tag: UInt32) -> Bool {
        document.capabilities.contains(.explicitReplacement)
    }

    private func native(_ report: ObservedRange) -> NSRange {
        switch report {
        case .value(let range): return NSRange(location: range.location, length: range.length)
        case .absent: return NSRange(location: NSNotFound, length: 0)
        case .forbidden, .unavailable: return NSRange(location: NSNotFound, length: NSNotFound)
        }
    }

    @objc func markedRange() -> NSRange { native(document.underline) }
    // An event during the nth query of the selection, after its answer.
    var afterSelectionQuery: (Int, () throws -> Void)?
    private var selectionQueries = 0

    @objc func selectedRange() -> NSRange {
        let answer = native(document.selectedRange())
        selectionQueries += 1
        if let (count, hook) = afterSelectionQuery, count == selectionQueries {
            afterSelectionQuery = nil
            do { try hook() } catch { failure = error }
        }
        return answer
    }
    @objc func length() -> UInt { UInt(document.length) }

    @objc(stringFromRange:actualRange:)
    func read(_ range: NSRange, actualRange: NSRangePointer?) -> String? {
        guard let span = DocumentRange(location: range.location, length: range.length),
              let text = document.read(span) else { return nil }
        if let answered = document.answeredRange(span) { actualRange?.pointee = answered }
        return text
    }

    @objc(setMarkedText:selectionRange:replacementRange:)
    func mark(_ value: NSAttributedString, cursor: NSRange, replacement: NSRange) {
        let offset = cursor.location == NSNotFound ? value.length : cursor.location
        apply(value.string, replacement, cursor: offset..<(offset + cursor.length))
    }

    @objc(insertText:replacementRange:)
    func commit(_ value: String, replacement: NSRange) {
        document.lastInsertedRange = replacement
        apply(value, replacement, cursor: nil)
    }

    private func apply(_ value: String, _ replacement: NSRange, cursor: Range<Int>?) {
        calls += 1
        do {
            try onWrite?()
            if applies {
                let target = replacement.location == NSNotFound ? nil : Range(replacement)
                try document.replace(value, at: target, cursor: cursor)
            }
            try afterWrite?()
        } catch {
            // A throwing hook must fail its enclosing test after ObjC returns.
            failure = error
        }
    }
}
