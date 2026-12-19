// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import TitiqBridge

// The bridge's names and Core's, case by case: no protobuf number crosses
// the boundary (#345, #356). The bridge maps the protobuf enums to its own by
// name (BridgeNames.h); these map its own to Core's. An enum field the bridge
// left out stays nil: an omitted mode never implies direct input. Each enum
// the bridge names is closed, so every switch here lists all its cases.
extension InputMode {
    init(_ raw: TitiqInputMode) {
        switch raw {
        case .direct: self = .direct
        case .hiragana: self = .hiragana
        case .fullKatakana: self = .fullKatakana
        case .halfASCII: self = .halfASCII
        case .fullASCII: self = .fullASCII
        case .halfKatakana: self = .halfKatakana
        }
    }

    // The bridge enum's own values: one held in an NSNumber, or nil.
    init?(bridged value: NSNumber?) {
        guard let value, let raw = TitiqInputMode(rawValue: value.int32Value) else { return nil }
        self.init(raw)
    }

    var bridged: TitiqInputMode {
        switch self {
        case .direct: .direct
        case .hiragana: .hiragana
        case .fullKatakana: .fullKatakana
        case .halfASCII: .halfASCII
        case .fullASCII: .fullASCII
        case .halfKatakana: .halfKatakana
        }
    }
}

// An error the bridge could not name is a failure: it never reads as success.
extension Reply.Error {
    init(_ raw: TitiqReplyError) {
        switch raw {
        case .success: self = .success
        case .failure: self = .failure
        case .restoreFailed: self = .restoreFailed
        case .other: self = .other
        }
    }
}

extension CandidateCategory {
    init(_ raw: TitiqCandidateCategory) {
        switch raw {
        case .conversion: self = .conversion
        case .prediction: self = .prediction
        case .suggestion: self = .suggestion
        case .transliteration: self = .transliteration
        case .usage: self = .usage
        }
    }

    var bridged: TitiqCandidateCategory {
        switch self {
        case .conversion: .conversion
        case .prediction: .prediction
        case .suggestion: .suggestion
        case .transliteration: .transliteration
        case .usage: .usage
        }
    }
}

extension CandidateAction.Kind {
    init(_ raw: TitiqRowAction) {
        switch raw {
        case .select: self = .select
        case .highlight: self = .highlight
        case .submit: self = .submit
        case .pin: self = .pin
        case .unpin: self = .unpin
        }
    }

    var bridged: TitiqRowAction {
        switch self {
        case .select: .select
        case .highlight: .highlight
        case .submit: .submit
        case .pin: .pin
        case .unpin: .unpin
        }
    }
}

extension CandidatePage {
    init(_ page: TitiqCandidatePage) {
        category = page.category.flatMap { TitiqCandidateCategory(rawValue: $0.int32Value) }
            .map(CandidateCategory.init)
        rows = page.rows.map {
            CandidateRow(index: $0.index, id: $0.candidateID?.int32Value, value: $0.value,
                         pinned: $0.pinned?.boolValue, pinEligible: $0.pinEligible?.boolValue)
        }
        focusedIndex = page.focusedIndex?.uint32Value
        total = page.size
        pageSize = page.pageSize?.uint32Value
        position = page.position
    }
}

extension Reply.Callback {
    init(_ raw: TitiqCallback) {
        action = raw.action.flatMap { TitiqCallbackAction(rawValue: $0.int32Value) }.map(Reply.CallbackAction.init)
        generation = raw.generation?.uint32Value
        reading = raw.reading
        delayMilliseconds = raw.delayMillisec?.uint32Value
        commandData = raw.commandData
    }
}

extension Reply {
    init(_ raw: TitiqKeyReply) {
        sent = raw.sent
        sessionID = raw.sessionID?.uint64Value
        error = raw.errorCode.map { TitiqReplyError(rawValue: $0.int32Value).map(Error.init) ?? .other }
        consumed = raw.consumed?.boolValue
        privateInput = raw.privateInput?.boolValue
        mode = InputMode(bridged: raw.mode)
        status = raw.status.map { value in
            Status(activated: value.activated?.boolValue,
                   mode: InputMode(bridged: value.mode),
                   comebackMode: InputMode(bridged: value.comebackMode),
                   undoAvailable: value.undoAvailable?.boolValue)
        }
        result = raw.result.map {
            Commit(type: raw.resultType?.int32Value, text: $0, key: raw.resultKey,
                   cursorOffset: raw.resultCursorOffset?.int32Value, undoID: raw.undoID?.uint64Value)
        }
        preedit = raw.segments.map { segments in
            Preedit(cursor: raw.cursor?.uint32Value,
                    highlightedPosition: raw.highlightedPosition?.uint32Value,
                    toggleable: raw.toggleable?.boolValue, segments: segments.map {
                        Segment(annotation: $0.annotation, value: $0.value, scalarCount: $0.valueLength,
                                key: $0.key, pendingRoman: $0.pendingRoman?.boolValue,
                                correctedReading: $0.correctedReading,
                                readingCorrectionType: $0.readingCorrectionType?.int32Value)
                    })
        }
        deletion = raw.hasDeletion ? Deletion(offset: raw.deletionOffset?.int32Value,
                                               length: raw.deletionLength?.int32Value) : nil
        candidates = raw.candidates.map(CandidatePage.init)
        callback = raw.callback.map(Callback.init)
        launchTool = raw.launchTool.flatMap { TitiqTool(rawValue: $0.int32Value) }.map(Tool.init)
        url = raw.url
        live = Live(conversion: raw.liveConversion?.boolValue,
                    pending: raw.liveConversionPending?.boolValue,
                    reading: raw.preLiveConversionReading?.boolValue,
                    correctionPending: raw.zenzLiveCorrectionPending?.boolValue,
                    precedingTextRequestLength: raw.zenzPrecedingTextRequestLength?.uint32Value)
        replayKeyAfterCommit = raw.replayKeyAfterCommit?.boolValue
        renderData = raw.renderData
    }
}

extension Reply.CallbackAction {
    init(_ raw: TitiqCallbackAction) {
        switch raw {
        case .correction: self = .correction
        case .reconvert: self = .reconvert
        case .undo: self = .undo
        case .other: self = .other
        }
    }
}

extension Reply.Tool {
    init(_ raw: TitiqTool) {
        switch raw {
        case .config: self = .config
        case .dictionary: self = .dictionary
        case .wordRegister: self = .wordRegister
        }
    }

    var bridged: TitiqTool {
        switch self {
        case .config: .config
        case .dictionary: .dictionary
        case .wordRegister: .wordRegister
        }
    }
}
