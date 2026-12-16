// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

@testable import TitiqInput

// App-side UTF-16 model. Keep the real replacement range separate from
// the report; an implicit insertion uses the actual mark or selection.
final class FakeDocument {
    enum Error: Swift.Error { case invalidRange, unexpectedDelegation }
    private var units: [UInt16]
    var selection: Range<Int>
    var mark: Range<Int>?
    var reportedMark: ObservedRange?
    var secure = false
    var readable = true
    var ignoresReplacement = false
    private(set) var selectionReads = 0
    private(set) var textReads = 0

    init(_ text: String = "前後", selection: Range<Int> = 1..<1) {
        units = Array(text.utf16)
        self.selection = selection
    }

    var text: String { String(decoding: units, as: UTF16.self) }
    var markedText: String? { mark.map { String(decoding: units[$0], as: UTF16.self) } }

    private func range(_ span: Range<Int>) -> DocumentRange? {
        DocumentRange(location: span.lowerBound, length: span.count)
    }

    var observation: Observation {
        let underline = reportedMark ?? mark.flatMap(range).map(ObservedRange.value) ?? .absent
        if secure { return .protected(mark: underline) }
        return .normal(mark: underline, selection: range(selection).map(ObservedRange.value) ?? .unavailable)
    }

    // Only explicit selection reconversion may call this under protection.
    func selectedText() -> Observed<SelectedText> {
        selectionReads += 1
        guard !selection.isEmpty else { return .absent }
        guard readable, let span = range(selection), span.end <= units.count,
              let value = SelectedText(range: span, text: String(decoding: units[selection], as: UTF16.self))
        else { return .unavailable }
        return .value(value)
    }

    func check(_ proof: Proof) -> Bool {
        let protection: Protection = secure ? .protected : .normal
        switch proof {
        case .selection(let original, let expected):
            return expected == protection && selectedText() == .value(original)
        case .mark(let span, let text, let expected, _, _):
            guard expected == protection else { return false }
            let underline: ObservedRange
            switch observation {
            case .normal(let mark, _), .protected(let mark): underline = mark
            }
            guard underline == .value(span) else { return false }
            return secure || matches(span, text)
        case .commit(let span, let text, let caret):
            return !secure && range(selection) == caret && matches(span, text)
        }
    }

    private func matches(_ span: DocumentRange, _ text: String) -> Bool {
        textReads += 1
        return readable && span.end <= units.count &&
            units[span.location..<span.end].elementsEqual(text.utf16)
    }

    func write(_ permit: consuming Permit) throws {
        let explicit: Range<Int>?
        switch permit.plan.target {
        case .noMark, .mark, .implicitMark: explicit = nil
        case .selection(let span): explicit = span.location..<span.end
        }
        switch permit.plan.action {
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
