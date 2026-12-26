// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

let second: UInt64 = 1_000_000_000

// When a converter answers again, in the time of a rig (#478).
@MainActor
final class ConverterDelay {
    enum Trouble {
        case none
        // It runs and answers nothing before this time.
        case silent(until: UInt64)
        // It ended. A start that is asked for takes this long.
        case ended(takes: UInt64)
    }
    private let rig: CoreRig
    private var trouble = Trouble.none
    private var readyAt: UInt64?
    private var waited = false
    private var since: UInt64 = 0
    // Ends by itself after this many answers.
    var dies: Int?
    private(set) var asks = 0
    // Answers with kana for what was typed.
    var converts = true

    init(_ rig: CoreRig) { self.rig = rig }

    func set(_ trouble: Trouble) {
        self.trouble = trouble
        since = rig.clock
        waited = false
        readyAt = if case .silent(let until) = trouble { until } else { nil }
    }

    var isBack: Bool {
        if case .none = trouble { return true }
        guard let readyAt, rig.clock >= readyAt else { return false }
        trouble = .none
        return true
    }

    // A client knows of a silent one only once it waited for it.
    var isMissing: Bool {
        guard !isBack else { return false }
        if case .silent = trouble { return waited }
        return true
    }
    var mayAnswerLater: Bool { isBack || rig.clock - since < 30 * second }

    // Waits as the client does: once for one trouble, and not at all for what
    // only asks. Nil when it needs no time.
    func reach(_ answer: Patience.Answer, within left: UInt64) -> UInt64? {
        guard !isBack else { return nil }
        if case .ended(let takes) = trouble {
            guard answer != .leave else { return nil }
            if readyAt == nil {
                asks += 1
                readyAt = takes == .max ? .max : rig.clock + takes
            }
            guard answer == .wait else { return nil }
        }
        guard !waited, let readyAt else { return nil }
        waited = true
        let took = min(left, readyAt > rig.clock ? readyAt - rig.clock : 0)
        rig.clock += took
        rig.onTime?()
        return took
    }

    func answered() {
        guard let left = dies else { return }
        dies = left > 1 ? left - 1 : nil
        if left == 1 { set(.ended(takes: second)) }
    }
}

// Enough of the converter to tell what was converted from what was not.
enum Romaji {
    private static let table = [("kyo", "きょ"), ("ha", "は"), ("ka", "か"), ("a", "あ"), ("i", "い"), ("u", "う"),
                                ("o", "お"), (" ", "")]

    static func kana(_ text: String) -> String {
        if text == "きょう " { return "今日" }
        for (roman, kana) in table where text.hasSuffix(roman) { return text.dropLast(roman.count) + kana }
        return text
    }

    static func all(_ letters: String) -> String { letters.reduce("") { kana($0 + String($1)) } }
}
