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

// An application that waits three seconds for the answer to a key and then
// acts on the key itself, as was measured (#478): TextEdit types it over the
// mark and goes on reporting the mark, with the real caret and length. Chrome
// types it before the mark, and only its caret moves. Safari waits for the
// answer.
@MainActor
final class SlowField {
    enum App: CaseIterable, Sendable { case textEdit, safari, chrome }
    static let patience = 3 * second
    private static var begins: UInt64 = 0

    let app: App
    let rig: CoreRig
    let ended = EndedConverter()
    let delay: ConverterDelay
    private let model: FieldModel?
    // Another field of this input method, in which a key takes that long.
    func busy(_ seconds: Double) throws {
        let other = try SlowField(.safari)
        other.rig.clock = now
        other.rig.duringObservation = { _ in other.pass(seconds) }
        try other.press(.character, "a")
        rig.clock = other.now
    }

    // The keys the application still waits for, with when it began to.
    private struct Waiting {
        let start: UInt64
        let key: KeyKind
        let character: String
        var acted = false
    }
    private var waiting: [Waiting] = []
    var actsAt: UInt64 = 0
    var doc: FakeDocument { rig.document }
    var text: String { doc.text }
    var marked: String? { doc.markedText }
    var commits: Int { rig.log.filter { $0 == .commit }.count }

    init(_ app: App, live: Bool = false, probe: Bool = false, text: String = "x",
         tail: String = "") throws {
        self.app = app
        let caret = text.utf16.count
        switch app {
        case .textEdit:
            model = nil
            rig = try CoreRig(FakeDocument(text + tail, selection: caret..<caret), live: live, probe: probe)
        case .safari, .chrome:
            let field = try FieldModel(app == .safari ? .safari : .chromium, text + tail, at: caret, live: live,
                                       probe: probe)
            model = field
            rig = field.rig
        }
        delay = ConverterDelay(rig)
        ended.delay = delay
        rig.ended = ended
        // Never before an earlier test: the time events took is kept for all.
        Self.begins += 1000 * second
        rig.clock = Self.begins
        rig.onTime = { [unowned self] in timeOut() }
    }

    var now: UInt64 { rig.clock }
    func pass(_ seconds: Double) { rig.clock += UInt64(seconds * Double(second)) }
    func silent(_ seconds: Double) { delay.set(.silent(until: now + UInt64(seconds * Double(second)))) }
    func stop(takes seconds: Double) { delay.set(.ended(takes: UInt64(seconds * Double(second)))) }

    // What the application does by itself while a call is under way.
    var meanwhile: (() -> Void)?

    private func timeOut() {
        if let act = meanwhile, now >= actsAt {
            meanwhile = nil
            act()
        }
        guard app != .safari else { return }
        for index in waiting.indices where !waiting[index].acted
            && rig.clock - waiting[index].start > Self.patience {
            waiting[index].acted = true
            act(waiting[index].key, waiting[index].character)
        }
    }

    private func act(_ key: KeyKind, _ character: String) {
        let typed: String
        switch key {
        case .character, .shiftCharacter, .space: typed = character
        case .return: typed = "\n"
        case .delete:
            guard doc.mark != nil else {
                try? doc.delegated(.delete, character: "")
                return
            }
            typed = "\u{8}"
        // As measured, it types the character of the arrow.
        case .arrow: typed = "\u{1C}"
        default: return
        }
        guard app == .chrome, let mark = doc.mark else {
            let mark = doc.mark
            try? doc.replace(typed)
            if let mark { doc.overtyped = mark }
            return
        }
        let (caret, count, report) = (doc.selection, typed.utf16.count, doc.reportedMark)
        doc.mark = nil
        try? doc.replace(typed, at: mark.lowerBound..<mark.lowerBound)
        doc.mark = (mark.lowerBound + count)..<(mark.upperBound + count)
        doc.selection = (caret.lowerBound + count)..<(caret.upperBound + count)
        // As measured, it reports the mark where it was, and the caret itself.
        (doc.reportedMark, doc.reportedSelection) = (report, nil)
        doc.reportedText = doc.textWithoutMark
    }

    @discardableResult
    // sent: when the application gave the key to the system, if it reaches the
    // input method only now. pressed: when the user did, if the application was
    // busy itself.
    func press(_ key: KeyKind, _ character: String = "", sent: UInt64? = nil,
               pressed: UInt64? = nil) throws -> Disposition? {
        if sent == nil { model?.settle() }
        let input: FakeSession.Input = switch key {
        case .return: .enter
        case .escape: .escape
        case .delete: .delete
        case .character, .shiftCharacter, .backslash: .text(character)
        case .space: .text(" ")
        default: .modifier
        }
        waiting.append(Waiting(start: sent ?? now, key: key, character: character))
        timeOut()
        let answer = try rig.drive(.key(rig.owner, key), reply: nil, then: nil, input: input, literal: character,
                                    time: pressed ?? sent)
        timeOut()
        let acted = waiting.removeLast().acted
        checkReset()
        if answer == .passThrough, !acted {
            if let model { try model.pass(key, character) } else if key != .tab, key != .arrow, key != .escape {
                try doc.delegated(key, character: key == .space ? " " : character)
            }
        }
        return answer
    }

    // The session never has the reading of a mark with letters held.
    private func checkReset() {
        #expect(rig.core.unsent == nil || rig.core.phase.mark?.unsent == nil || rig.core.owesReset, "\(text)")
    }

    // A tenth of a second between two keys.
    func type(_ letters: String) throws {
        for letter in letters {
            try press(letter == " " ? .space : .character, String(letter))
            pass(0.1)
        }
    }

    // Lets the timers of this many seconds run, as the run loop does.
    func wait(_ seconds: Double) throws {
        let end = now + UInt64(seconds * Double(second))
        while let due = rig.timer.reservation?.due, rig.timer.fire != nil, due <= end {
            rig.clock = max(rig.clock, due)
            try rig.fireTimer()
            checkReset()
        }
        rig.clock = max(rig.clock, end)
    }

    // The converter answers again meanwhile. Chrome does not answer the text of
    // a mark, so there it takes a letter: what that adds is returned.
    func comesBack(_ seconds: Double, writes: Bool = false) throws -> String {
        rig.clearLog()
        try wait(seconds)
        guard app == .chrome else { return "" }
        if !writes { #expect(rig.writes.isEmpty, "\(text)") }
        try type("h")
        pass(2)
        try type("a")
        return "は"
    }

    func submit() throws { try rig.notify(.submit(rig.owner)) }

    func leaveAndComeBack() throws { try model?.leaveAndComeBack() }

    enum Trouble: CaseIterable, Sendable { case silent, ended }

    func begin(_ trouble: Trouble, _ seconds: Double) {
        if case .silent = trouble { silent(seconds) } else { stop(takes: seconds) }
    }

    static func troubled(_ app: App, _ trouble: Trouble = .silent, _ seconds: Double = 5, live: Bool = false,
                         probe: Bool = false) throws -> SlowField {
        let field = try SlowField(app, live: live, probe: probe)
        field.begin(trouble, seconds)
        return field
    }

    // Shows "kyou", held.
    static func held(_ app: App, _ letters: String = "kyou", _ seconds: Double = 20) throws -> SlowField {
        let field = try troubled(app, .silent, seconds)
        try field.type(letters)
        try #require(field.marked == letters.replacing(" ", with: ""), "\(field.text)")
        return field
    }
}
