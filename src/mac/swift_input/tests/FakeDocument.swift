// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
import TitiqBridge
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
    // What the product derives for this field: its client answers a bundle
    // that yields exactly these (DocumentClient.bundleIdentifier).
    var capabilities: FieldCapabilities = [.selectedRange, .surroundingText, .displayModeSwitch,
                                           .explicitReplacement]
    var readLimit = Int.max
    var onMarkRead: (() -> Void)?
    var onTextRead: (() -> Void)?
    var onLengthRead: (() -> Void)?
    // After each change of the text: the text before it, and what was named.
    var onReplaced: ((_ before: String, _ named: Range<Int>?) -> Void)?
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
    // TextEdit after it typed over a mark itself: until the next write it goes
    // on reporting that mark, and a write that names its place goes to the
    // caret (#478).
    var overtyped: Range<Int>? {
        didSet { reportedMark = overtyped.flatMap(range).map(ObservedRange.value) }
    }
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
    var textWithoutMark: String {
        String(decoding: units[..<(mark?.lowerBound ?? units.count)] + units[(mark?.upperBound ?? units.count)...],
               as: UTF16.self)
    }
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

    // Whether a read of `span` would answer text, without reading it.
    func answers(_ span: DocumentRange) -> Bool {
        let count = (reportedText.map { Array($0.utf16) } ?? units).count
        guard readable, span.length <= readLimit else { return false }
        return clipsReads ? span.location <= count : span.end <= count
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
        case .mark(let anchored, let expected):
            let (span, text) = (anchored.range, anchored.text)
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
        let named = overtyped != nil && explicit == overtyped ? nil : explicit
        let span = ignoresReplacement ? implicit : (named ?? implicit)
        let count = text.utf16.count
        let relative = cursor ?? count..<count
        guard span.lowerBound >= 0, span.upperBound <= units.count,
              relative.lowerBound >= 0, relative.upperBound <= count else { throw Error.invalidRange }
        let before = self.text
        units.replaceSubrange(span, with: text.utf16)
        if overtyped != nil { overtyped = nil }
        let start = span.lowerBound
        mark = cursor == nil || count == 0 ? nil : start..<(start + count)
        selection = (start + relative.lowerBound)..<(start + relative.upperBound)
        onReplaced?(before, explicit)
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

// The SDK receiver of a fake field. The fake host applies what actually
// crosses the ObjC boundary, not what the Core planned to send. A test may
// make one for a single call; CoreRig keeps one per field, as an
// application keeps its client, and scripts each write when it enters.
@MainActor
final class DocumentClient: NSObject {
    enum Query { case mark, selection, length, read }
    // What a write does when it enters: the event during it, whether the
    // field applies it, and the event after the text changed.
    struct Script {
        var during: (() throws -> Void)?
        var applies = true
        var after: (() throws -> Void)?
    }

    let document: FakeDocument
    var onWrite: (() throws -> Void)?
    var afterWrite: (() throws -> Void)?
    var applies = true
    // When set, each write takes its script here, not from the three above.
    var script: (() -> Script)?
    // When set, an event's error goes here, not to `failure`.
    var report: ((Error) -> Void)?
    // Called after each answer, before the query returns.
    var queried: ((Query) -> Void)?
    private(set) var failure: Error?

    init(_ document: FakeDocument) { self.document = document }

    private func record(_ error: Error) {
        if let report { report(error) } else { failure = error }
    }

    // Applications whose bundle gives each set of capabilities the product
    // knows (EditProof.capabilities). A set no application has is a test error.
    static let bundles = ["test.field", "com.microsoft.Word", "com.microsoft.Excel", "com.evernote.Evernote",
                          TitiqBundlePrefix() + ".Tool.DictionaryTool"]

    @objc var bundleIdentifier: String {
        let wanted = document.capabilities.subtracting(.explicitReplacement)
        let match = Self.bundles.first { EditProof.capabilities(bundle: $0, prefix: TitiqBundlePrefix()) == wanted }
        guard let match else {
            Issue.record("no application has the capabilities \(wanted)")
            return Self.bundles[0]
        }
        return match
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

    @objc func markedRange() -> NSRange {
        let answer = native(document.underline)
        queried?(.mark)
        return answer
    }

    @objc func selectedRange() -> NSRange {
        let answer = native(document.selectedRange())
        queried?(.selection)
        return answer
    }

    @objc func length() -> UInt {
        let answer = UInt(document.length)
        document.onLengthRead?()
        queried?(.length)
        return answer
    }

    @objc(stringFromRange:actualRange:)
    func read(_ range: NSRange, actualRange: NSRangePointer?) -> String? {
        defer { queried?(.read) }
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
        let current = script?() ?? Script(during: onWrite, applies: applies, after: afterWrite)
        do {
            try current.during?()
            if current.applies {
                let target = replacement.location == NSNotFound ? nil : Range(replacement)
                try document.replace(value, at: target, cursor: cursor)
            }
            try current.after?()
        } catch {
            // A throwing hook must fail its enclosing test after ObjC returns.
            record(error)
        }
    }
}

extension FakeDocument {
    // The adapter's last query of a selection read in this field: none when
    // it may not ask, the selection when there is nothing to read, the text
    // when it cannot be read, and else the selection once more.
    func lastSelectionQuery(_ capabilities: FieldCapabilities) -> (DocumentClient.Query, Int)? {
        guard capabilities.contains(.selectedRange) else { return nil }
        let reported = reportedSelection
            ?? DocumentRange(location: selection.lowerBound, length: selection.count)
                .map(ObservedRange.value) ?? .unavailable
        guard case .value(let span) = reported, span.length > 0 else { return (.selection, 1) }
        return answers(span) ? (.selection, 2) : (.read, 1)
    }

    // The adapter's last query of an observation: the mark under protection
    // or without a selection, else the length after the caret.
    func lastObservationQuery(_ capabilities: FieldCapabilities) -> DocumentClient.Query {
        secure || !capabilities.contains(.selectedRange) ? .mark : .length
    }
}
