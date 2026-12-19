// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import TitiqBridge

// Wire numbers from protocol/commands.proto. An omitted mode never implies
// direct input, and an unrecognized error never implies successful delivery.
extension InputMode {
    var wireValue: Int32 {
        switch self {
        case .direct: return 0
        case .hiragana: return 1
        case .fullKatakana: return 2
        case .halfASCII: return 3
        case .fullASCII: return 4
        case .halfKatakana: return 5
        }
    }

    init?(wireValue: Int32) {
        guard let mode = Self.allCases.first(where: { $0.wireValue == wireValue }) else { return nil }
        self = mode
    }
}

extension Reply.Error {
    init(wireValue: Int32) {
        switch wireValue {
        case 0: self = .success
        case 1: self = .failure
        case 2: self = .restoreFailed
        default: self = .unknown(wireValue)
        }
    }
}

extension CandidatePage {
    init(_ page: TitiqCandidatePage) {
        category = page.category.flatMap { CandidateCategory(rawValue: $0.int32Value) }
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
        error = raw.errorCode.map { Error(wireValue: $0.int32Value) }
        consumed = raw.consumed?.boolValue
        privateInput = raw.privateInput?.boolValue
        mode = raw.mode.flatMap { InputMode(wireValue: $0.int32Value) }
        status = raw.status.map { value in
            Status(activated: value.activated?.boolValue,
                   mode: value.mode.flatMap { InputMode(wireValue: $0.int32Value) },
                   comebackMode: value.comebackMode.flatMap { InputMode(wireValue: $0.int32Value) },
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
        launchTool = raw.launchTool.flatMap { TitiqTool(rawValue: $0.int32Value) }.flatMap(Tool.init)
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

// The bridge's names and Core's, case by case: no numbers cross.
extension Reply.CallbackAction {
    init(_ raw: TitiqCallbackAction) {
        switch raw {
        case .correction: self = .correction
        case .reconvert: self = .reconvert
        case .undo: self = .undo
        case .other: self = .other
        @unknown default: self = .other
        }
    }
}

extension Reply.Tool {
    init?(_ raw: TitiqTool) {
        switch raw {
        case .config: self = .config
        case .dictionary: self = .dictionary
        case .wordRegister: self = .wordRegister
        @unknown default: return nil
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
