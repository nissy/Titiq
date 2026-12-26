// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

@testable import TitiqInput

// A synthetic session has no access to Core or the application. Supplied
// conversion results determine spelling. Continuing input uses the session's
// own reading, even if the host never applied the preceding response.
struct FakeSession {
    enum Input {
        case text(String), enter, escape, delete, modifier, kana
    }

    var live: Bool
    private(set) var mode: InputMode
    private var comeback: InputMode?
    private(set) var requests: [Request] = []
    private var serial: UInt64 = 0
    private(set) var reading = ""
    private(set) var lastCommit: Reply.Commit?
    private(set) var commits = 0
    private(set) var undos = 0
    private(set) var resets = 0
    private(set) var failedResets = 0

    init(live: Bool, mode: InputMode) {
        self.live = live
        self.mode = mode
    }

    // A new session, or a key that brings its mode along.
    mutating func begin(_ mode: InputMode) {
        (self.mode, comeback) = (mode, nil)
    }

    mutating func clearLog() {
        requests.removeAll()
    }

    // The model deliberately does not convert kana or simulate learning.
    func response(to kind: Request.Kind, input: Input) -> Reply? {
        switch (kind, input) {
        case (.key, .text(let text)):
            return scriptedReply(reading + text, mode: mode, live: live)
        case (.key, .enter), (.submit, .enter):
            guard !reading.isEmpty else { return scriptedReply(mode: mode, consumed: false) }
            return scriptedReply(commit: reading, mode: comeback ?? mode, undoID: serial + 1, live: live)
        case (.key, .escape), (.key, .delete):
            guard !reading.isEmpty else { return scriptedReply(mode: mode, consumed: false) }
            let rest = if case .delete = input { String(reading.dropLast()) } else { "" }
            return scriptedReply(rest.isEmpty ? nil : rest, mode: mode, live: live)
        case (.key, .modifier):
            return scriptedReply(mode: mode, consumed: false)
        case (.prepareUndo(let id), .kana), (.undo(let id), .kana):
            guard let commit = lastCommit, commit.undoID == id, reading.isEmpty,
                  let count = Int32(exactly: commit.text.unicodeScalars.count)
            else { return scriptedReply(mode: mode, consumed: false) }
            return scriptedReply(commit.text, mode: mode, deletion: .init(offset: -count, length: count), live: live)
        default:
            return nil
        }
    }

    func resetReply(succeeds: Bool) -> Reply {
        scriptedReply(mode: succeeds ? (comeback ?? mode) : nil, consumed: succeeds ? !reading.isEmpty : nil,
                      sent: succeeds, error: succeeds ? .success : .failure)
    }

    // This happens before re-entry and delivery to Core. A cancelled request
    // never reaches this boundary. PREPARE_UNDO is only a preview.
    mutating func apply(_ reply: Reply, to request: Request) {
        requests.append(request)
        if reply.error == .restoreFailed {
            clear()
            return
        }
        let succeeded = reply.sent && (reply.error == .success || reply.error == nil)
        switch request.kind {
        case .resetContext:
            if succeeded { resets += 1 } else { failedResets += 1 }
            clear()
            return
        case .prepareUndo, .testKey:
            return
        case .undo(let id):
            guard succeeded, reply.consumed == true, lastCommit?.undoID == id,
                  reply.deletion != nil, reply.preedit != nil else { return }
            undos += 1
        default:
            guard succeeded, reply.consumed == true else { return }
        }
        if let reported = reply.status?.mode ?? reply.mode {
            mode = reply.status?.activated == false ? .direct : reported
            comeback = reply.status?.comebackMode
        }
        if let result = reply.result, !result.text.isEmpty {
            commits += 1
            serial = max(serial, result.undoID ?? 0)
        }
        reading = reply.preedit?.text ?? ""
        let protect = request.context.text == .protected || request.context.privateInput == true ||
            reply.privateInput == true
        lastCommit = protect || !reading.isEmpty ? nil : reply.result
    }

    private mutating func clear() {
        if let comeback { mode = comeback }
        comeback = nil
        reading = ""
        lastCommit = nil
    }
}
