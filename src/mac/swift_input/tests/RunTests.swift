// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// What ends or prevents a run of the executor.
@MainActor
struct RunTests {
    // #317 e: a driver whose field went away without a deactivation keeps its
    // Core, but its due correction finds no client and runs nothing (#346 covers
    // the handover between drivers).
    @Test(arguments: [false, true])
    func dueCorrectionRunsNothingOnceTheFieldIsGone(released: Bool) throws {
        let rig = try CoreRig(live: true)
        try rig.key(.character, scriptedReply("にほん", callback: .init(
            action: .correction, generation: 10, reading: "にほん", delayMilliseconds: 10)))
        let due = try #require(rig.timer.reservation)
        rig.clock = due.due
        rig.clearLog()
        if released { rig.releaseClient() }
        try rig.fireTimer(released ? nil : scriptedReply("日本"))
        #expect(rig.log.contains(.correct) == !released, "\(rig.log)")
        #expect(rig.writes.isEmpty == released)
        #expect(rig.document.markedText == (released ? "にほん" : "日本"))
    }

    // TextEdit hands over the next key while the due correction reads the
    // field (seen on the virtual Mac, #297). The key wins: the correction
    // sends and writes nothing. It came in the read of the selection, mostly,
    // and of the mark; the last read is the one nothing else follows.
    enum Read: CaseIterable { case mark, selection, last }

    @Test(arguments: [false, true], Read.allCases)
    func aKeyOvertakesTheDueCorrection(live: Bool, read: Read) throws {
        for ending in [false, true] { try overtake(live, read, ending: ending) }
    }

    private func overtake(_ live: Bool, _ read: Read, ending: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("にほん", callback: .init(
            action: .correction, generation: 10, reading: "にほん", delayMilliseconds: 10), live: live))
        rig.clock = try #require(rig.timer.reservation).due
        rig.clearLog()
        var inner: Disposition?
        let press: CoreRig.Hook = { inner = try $0.press(ending ? .enter : .text("い"), character: "i") }
        let document = rig.document
        let once: () -> Void = { [unowned document, unowned rig] in
            (document.onMarkRead, document.onSelectedRangeRead) = (nil, nil)
            do { try press(rig) } catch { Issue.record(error) }
        }
        switch read {
        case .mark: document.onMarkRead = once
        case .selection: document.onSelectedRangeRead = once
        case .last: rig.duringObservation = press
        }
        try rig.fireTimer()
        let typed = ending ? "にほん" : "にほんい"
        #expect(inner == .consumed && !rig.log.contains(.correct), "\(rig.log)")
        #expect(rig.writes.count == 1 && rig.document.text == "前" + typed + "後")
        #expect(rig.document.markedText == (ending ? nil : typed))
    }

    // The rig stops a run at its first error: the executor runs nothing after
    // it, the timer's run included (#316).
    private struct Stop: Error {}

    @Test func anErrorStopsTheRun() throws {
        let rig = try CoreRig(live: true)
        let text = rig.document.text
        rig.beforeSend = { _ in throw Stop() }
        #expect(throws: Stop.self) { try rig.key(.character, scriptedReply("あ")) }
        #expect(rig.writes.isEmpty)
        #expect(rig.document.text == text)
    }

    @Test func anErrorStopsTheTimersRun() throws {
        let rig = try CoreRig(live: true)
        try rig.key(.character, scriptedReply("にほん", callback: .init(action: .correction, generation: 10,
                                                                   reading: "にほん", delayMilliseconds: 10)))
        let reservation = try #require(rig.timer.reservation)
        rig.clock = reservation.due
        let writes = rig.writes.count
        let marked = rig.document.markedText
        rig.beforeSend = { _ in throw Stop() }
        #expect(throws: Stop.self) { try rig.fireTimer(scriptedReply("日本")) }
        #expect(rig.writes.count == writes)
        #expect(rig.document.markedText == marked)
    }
}

// #548: the page changes its contents without a new IMK activation.
// Chrome still reports the previous mark and caret. Use the existing
// Chromium model for the copy without the mark, not the new page text.
extension RunTests {
    enum PageChange: CaseIterable { case clear, replace, prepend, focus }

    private func waitingInChrome() throws -> FieldModel {
        let field = try FieldModel(.chromium, "", at: 0, live: true)
        let rig = field.rig
        let poll = Reply.Callback(action: .correction, generation: 1, reading: "きょう", delayMilliseconds: 90)
        try rig.key(.character, scriptedReply("きょう", callback: poll, live: true))
        try #require(field.doc.markedText == "きょう")
        rig.clock = try #require(rig.timer.reservation).due
        rig.clearLog()
        return field
    }

    // A DOM edit is not an IME write. The same client can also start
    // directing edits to another input element in the same page.
    private func changePage(_ change: PageChange, in field: FieldModel) throws -> String {
        let doc = field.doc
        let word = try #require(doc.markedText)
        let mark = doc.underline
        let caret = doc.selectedRange()
        let text = switch change {
        case .clear: ""
        case .replace: "XYZ"
        case .prepend: "XYZ" + word
        case .focus: "別欄"
        }
        let update = doc.onReplaced
        doc.onReplaced = nil
        defer { doc.onReplaced = update }
        try doc.replace(text, at: 0..<doc.text.utf16.count)
        doc.reportedMark = mark
        doc.reportedSelection = caret
        try #require(doc.mark == nil && doc.text == text && doc.reportedLength == 0)
        try #require(doc.underline == mark && doc.selectedRange() == caret)
        return text
    }

    @Test(arguments: PageChange.allCases)
    func chromeCorrectionCannotRewriteAPageChange(change: PageChange) throws {
        let field = try waitingInChrome()
        let expected = try changePage(change, in: field)
        let rig = field.rig
        rig.converter.replyIfCorrectionSent = scriptedReply("今日", live: true)
        try rig.fireTimer()
        #expect(rig.writes.isEmpty)
        #expect(field.doc.text == expected)
        #expect(field.doc.mark == nil)
        if change == .focus {
            #expect(try rig.press(.text("あ"), character: "a") == .consumed)
            #expect(field.doc.text == expected + "あ")
            #expect(field.doc.markedText == "あ")
        }
    }

    // The timer already ran before the page changed. Let the session
    // supply the next reading so a stale word cannot be scripted away.
    @Test(arguments: [PageChange.clear, .prepend])
    func chromeTypingAfterAPageChangeStartsANewWord(change: PageChange) throws {
        let field = try waitingInChrome()
        let rig = field.rig
        try rig.fireTimer(scriptedReply("今日", live: true))
        try #require(field.doc.markedText == "今日" && rig.log.contains(.correct))
        let text = try changePage(change, in: field)
        rig.clearLog()
        #expect(try rig.press(.text("あ"), character: "a") == .consumed)
        #expect(field.doc.text == text + "あ")
        #expect(field.doc.markedText == "あ")
    }
}
