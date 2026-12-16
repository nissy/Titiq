// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// Classify output before starting any host call. A split is deliberately not
// a sequence of ordinary writes: its remainder needs its own anchored proof.
enum ReplyWrites {
    case none
    case single(WriteAction)
    case split(commit: String, remainder: String, selection: MarkedRange)
    case unresolved

    init(_ reply: Reply, replacing: Bool) {
        guard reply.sent, reply.error == nil || reply.error == .success,
              reply.deletion == nil else {
            self = .unresolved
            return
        }
        guard reply.consumed == true else {
            self = .none
            return
        }
        if let preedit = reply.preedit, case let text = preedit.text, !text.isEmpty {
            // The live cursor can refer to a longer reading than the preview
            // (e.g. あい → 愛). IMK receives an unspecified selection for it.
            let offset = reply.live.conversion == true ? UInt32(exactly: text.unicodeScalars.count)
                                                        : preedit.cursor
            guard let cursor = offset,
                  let selection = MarkedRange(cursor: cursor, in: text) else {
                self = .unresolved
                return
            }
            if let result = reply.result, !result.text.isEmpty {
                self = .split(commit: result.text, remainder: text, selection: selection)
            } else {
                self = .single(.mark(text, selection: selection))
            }
        } else if let result = reply.result {
            self = .single(.commit(result.text))
        } else if replacing, let start = MarkedRange(cursor: 0, in: "") {
            self = .single(.mark("", selection: start))
        } else {
            self = .none
        }
    }
}
