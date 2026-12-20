// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

struct InputSettings: Sendable {
    let mode: InputMode
    let liveConversion: Bool
    let correctionContext: Bool
    let yenAsBackslash: Bool
}

struct FieldCapabilities: OptionSet, Sendable {
    let rawValue: UInt8

    static let selectedRange = Self(rawValue: 1 << 0)
    static let surroundingText = Self(rawValue: 1 << 1)
    static let explicitReplacement = Self(rawValue: 1 << 2)
    static let displayModeSwitch = Self(rawValue: 1 << 3)
    static let suppressLiveConversion = Self(rawValue: 1 << 4)
    static let suppressSuggestion = Self(rawValue: 1 << 5)
}

struct RequestContext: Sendable {
    enum Text: Equatable, Sendable {
        case normal(preceding: String?, correctionPreceding: String?)
        case protected
    }

    let settings: InputSettings
    let capabilities: FieldCapabilities
    let text: Text
    // A host declaration about learning is independent of document access.
    let privateInput: Bool?

    init(settings: InputSettings, capabilities: FieldCapabilities, text: Text, privateInput: Bool?) {
        self.settings = settings
        self.capabilities = capabilities
        self.privateInput = privateInput
        switch text {
        case .protected:
            self.text = .protected
        case .normal(let preceding, let correction):
            // Keep an explicit empty prefix at the start of a document.
            let readable = capabilities.contains([.selectedRange, .surroundingText])
            self.text = .normal(preceding: readable ? preceding : nil,
                                correctionPreceding: readable && settings.correctionContext ? correction : nil)
        }
    }
}

// The mark reported by the client can start at the end of the actual text.
// Only an independently checked original range can anchor a subsequent write.
struct WriteAnchor: Sendable {
    let original: DocumentRange
    let documentLength: Int?
    let commitCursorOffset: Int32  // Scalars from the end of Result.value.
    let priorText: String?
    let priorSelection: DocumentRange?
    let knownLength: Int?
    let prefix: SelectedText?

    init(original: DocumentRange, documentLength: Int?, commitCursorOffset: Int32,
         priorText: String? = nil, priorSelection: DocumentRange? = nil,
         knownLength: Int? = nil, prefix: SelectedText? = nil) {
        self.original = original
        self.documentLength = documentLength
        self.commitCursorOffset = commitCursorOffset
        self.priorText = priorText
        self.priorSelection = priorSelection
        self.knownLength = knownLength
        self.prefix = prefix
    }

    // Where the mark this write replaces was last proven (EditProof.verify).
    var priorSpan: AnchoredSpan? {
        priorText.map { AnchoredSpan(range: original, text: $0, knownLength: knownLength,
                                     previousCaret: priorSelection) }
    }
}

struct ExpectedChange: Equatable, Sendable {
    let written: DocumentRange
    let selection: DocumentRange
    let documentLength: Int?
}

extension WritePlan {
    init(token: Token, ordinal: WriteOrdinal, protection: Protection, target: WriteTarget, action: WriteAction) {
        self.init(token: token, ordinal: ordinal, protection: protection, target: target, action: action, anchor: nil)
    }

    // An expected change is not evidence that the application accepted it.
    // Without one, the plan cannot establish a destination for a remainder.
    var expectedChange: ExpectedChange? {
        guard protection == .normal, let anchor else { return nil }
        let original = anchor.original
        if case .selection(let range) = target, range != original { return nil }
        let text: String
        let relative: MarkedRange
        switch action {
        case .commit(let value):
            let offset = value.unicodeScalars.count + Int(anchor.commitCursorOffset)
            guard let cursor = UInt32(exactly: offset),
                  let caret = MarkedRange(cursor: cursor, in: value) else { return nil }
            text = value
            relative = caret
        case .mark(let value, let selection):
            guard MarkedRange(location: selection.location, length: selection.length, in: value) != nil
            else { return nil }
            text = value
            relative = selection
        }
        guard let span = DocumentRange(location: original.location, length: text.utf16.count),
              let selection = DocumentRange(location: span.location + relative.location, length: relative.length)
        else { return nil }
        var length: Int?
        if let previous = anchor.documentLength {
            guard previous >= original.end, previous < Int.max,
                  let tail = DocumentRange(location: span.end, length: previous - original.end)
            else { return nil }
            length = tail.end
        }
        return ExpectedChange(written: span, selection: selection, documentLength: length)
    }
}

// The output's live flag describes this display; the user's live preference
// may still be on while explicitly selecting a single clause.
struct MarkStyle: Sendable {
    static let plain = MarkStyle(nil)
    let unspecifiedSelection: Bool
    let highlights: [Range<Int>]  // UTF-16 offsets relative to the displayed mark.

    init(_ reply: Reply?) {
        let segments = reply?.preedit?.segments ?? []
        unspecifiedSelection = reply?.live.conversion == true && segments.contains { !$0.value.isEmpty }
        if unspecifiedSelection {
            highlights = []
            return
        }
        var offset = 0
        var ranges: [Range<Int>] = []
        for segment in segments {
            let end = offset + segment.value.utf16.count
            if segment.highlighted && offset != end { ranges.append(offset..<end) }
            offset = end
        }
        highlights = ranges
    }

    // The same style after `count` held units shown ahead of the reply (#211).
    init(_ other: MarkStyle, shiftedBy count: Int) {
        unspecifiedSelection = other.unspecifiedSelection
        highlights = other.highlights.map { ($0.lowerBound + count)..<($0.upperBound + count) }
    }
}
