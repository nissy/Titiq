// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Carbon
import TitiqBridge

// #285 measurement of what a field states about protection, for the
// disposable VM only, and only in a trace build made with --secure-probe:
// Chrome crashes when it is asked at a password field (#478). Kept: which fixed combinations of case names were seen,
// never how often, so nothing tells how many keys were typed while protected.
// Nothing about the text, the time, the process or the application is kept.
// The client is asked only on activation, on a mode request and when a key
// finds protection changed. A trace line is never written while any process
// holds secure input, so what was seen is written after it ends.
@MainActor
enum SecureProbe {
    private static var seen: Set<String> = []
    private static var lastSecure: Bool?
    // A query can let IMK in; an observation never nests.
    private static var observing = false

    private static func answer(_ value: Int32) -> String { value < 0 ? "unknown" : String(value) }

    // Called when an input has finished, after its last trace line: the
    // trace checker reads an IMK call and its event as adjacent lines.
    // IsSecureEventInputEnabled directly, as HostAdapter.secureInput writes
    // trace lines of its own.
    static func observe(_ kind: Event.Kind, _ client: AnyObject, current: () -> Bool) {
        guard !observing, current() else { return }
        observing = true
        defer { observing = false }
        let secure = IsSecureEventInputEnabled()
        let entry: String
        switch kind {
        case .focus(_, .activate): entry = "activate"
        // The mode macOS or the user requested, not proof of the selected source.
        case .input(_, .mode(let mode)): entry = "mode(\(mode.rawValue))"
        case .input(_, .key) where secure != lastSecure: entry = "key"
        default: return
        }
        // 'enis': enabled input sources; 'inis': input source override (TextServices.h).
        let enabled = answer(TitiqTraceSupportsProperty(client, 0x656E_6973))
        guard current() else { return }
        let override = answer(TitiqTraceSupportsProperty(client, 0x696E_6973))
        guard current() else { return }
        // Protection changing while the client answered proves neither state.
        guard IsSecureEventInputEnabled() == secure else {
            lastSecure = nil
            return
        }
        lastSecure = secure
        seen.insert("entry=\(entry) secure=\(secure ? 1 : 0) enis=\(enabled) inis=\(override)")
        guard !secure else { return }
        for observation in seen.sorted() { TitiqTrace("secure.probe \(observation)") }
        seen.removeAll()
    }
}
