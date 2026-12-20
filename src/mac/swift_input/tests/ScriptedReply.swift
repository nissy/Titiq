// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

@testable import TitiqInput

// Script only the external Client's replies. Neither these replies nor the
// IME-side insertions below are observations of Session or learning.
func scriptedReply(_ mark: String? = nil, commit: String? = nil,
                   mode: InputMode? = .hiragana, comeback: InputMode? = nil, consumed: Bool? = true,
                   sent: Bool = true, error: Reply.Error? = .success,
                   candidates: CandidatePage? = nil, callback: Reply.Callback? = nil,
                   undoID: UInt64? = nil, deletion: Reply.Deletion? = nil,
                   cursorOffset: Int32? = nil, preeditCursor: UInt32? = nil, live: Bool? = nil,
                   precedingLength: UInt32? = nil, replayKeyAfterCommit: Bool? = nil) -> Reply {
    let result = commit.map {
        Reply.Commit(text: $0, key: nil, cursorOffset: cursorOffset, undoID: undoID)
    }
    let preedit = mark.map { text in
        let count = UInt32(text.unicodeScalars.count)
        let segment = Reply.Segment(highlighted: false, value: text, scalarCount: count,
                                    key: nil, pendingRoman: nil, correctedReading: nil)
        return Reply.Preedit(cursor: preeditCursor ?? count, highlightedPosition: nil, toggleable: nil,
                             segments: [segment])
    }
    return Reply(sent: sent, sessionID: 1, error: error, consumed: consumed, privateInput: nil,
                 mode: mode, status: mode.map {
                     .init(activated: $0 != .direct, mode: $0, comebackMode: comeback, undoAvailable: nil)
                 },
                 result: result, preedit: preedit, deletion: deletion, candidates: candidates,
                 callback: callback, live: .init(conversion: live, pending: nil, reading: nil,
                                                 correctionPending: callback != nil,
                                                 precedingTextRequestLength: precedingLength),
                 replayKeyAfterCommit: replayKeyAfterCommit)
}
