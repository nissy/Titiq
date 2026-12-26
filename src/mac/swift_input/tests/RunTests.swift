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

    // The client boundary: check the actual request. Session tests cover
    // which conversion and callback it returns for this policy.
    private func todayInChrome() throws -> FieldModel {
        let field = try FieldModel(.chromium, "", at: 0, live: true)
        let rig = field.rig
        try rig.key(.character, scriptedReply("今日", live: true))
        let key = try #require(rig.requests.last)
        #expect(CoreRig.Action(key.kind) == .key && key.immediateLiveConversion)
        try #require(field.doc.markedText == "今日")
        #expect(rig.timer.reservation == nil && !rig.log.contains(.correct))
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
        let field = try todayInChrome()
        let expected = try changePage(change, in: field)
        let rig = field.rig
        rig.clock += 400_000_000
        if rig.timer.fire != nil { try rig.fireTimer(scriptedReply("今日", live: true)) }
        #expect(rig.writes.isEmpty && !rig.log.contains(.correct))
        #expect(field.doc.text == expected)
        #expect(field.doc.mark == nil)
    }

    // No new IMK activation, even though the application now writes to a
    // different field. Keep this independent of edits within the same field.
    @Test func firstKeyInAnotherChromeFieldStartsANewWord() throws {
        try typeAfterPageChange(.focus)
    }

    @Test(arguments: [PageChange.clear, .prepend])
    func chromeTypingAfterAPageChangeStartsANewWord(change: PageChange) throws {
        try typeAfterPageChange(change)
    }

    // Let the session supply the next reading so a stale word cannot be
    // scripted away.
    private func typeAfterPageChange(_ change: PageChange) throws {
        let field = try todayInChrome()
        let rig = field.rig
        let text = try changePage(change, in: field)
        rig.clearLog()
        #expect(try rig.press(.text("あ"), character: "a") == .consumed)
        #expect(field.doc.text == text + "あ")
        #expect(field.doc.markedText == "あ")
    }

    // A malformed reply cannot arm even a zero-delay automatic poll.
    // Even the explicit-wait tag is inconsistent with a live display.
    @Test(arguments: [true, false, nil] as [Bool?])
    func immediateLiveDisplayRejectsAnyCorrectionPoll(automatic: Bool?) throws {
        let field = try FieldModel(.chromium, "", at: 0, live: true)
        let rig = field.rig
        let poll = Reply.Callback(action: .correction, generation: 1, reading: "きょう",
                                  delayMilliseconds: automatic == nil ? 0 : 90, automaticLiveCorrection: automatic)
        try rig.key(.character, scriptedReply("今日", callback: poll, live: true))
        #expect(rig.timer.reservation == nil && !rig.log.contains(.correct))
        #expect(field.doc.text == "今日")
    }

    // An explicit conversion uses the same command, even on a custom key.
    @Test(arguments: [KeyKind.space, .other])
    func anExplicitWaitStillRunsOnAnUnverifiableField(key: KeyKind) throws {
        let field = try FieldModel(.chromium, "", at: 0, live: false)
        let rig = field.rig
        try rig.key(.character, scriptedReply("きょう"))
        let poll = Reply.Callback(action: .correction, generation: 2, reading: "きょう",
                                  delayMilliseconds: 90, automaticLiveCorrection: false)
        try rig.key(key, scriptedReply("きょう", callback: poll))
        rig.clock = try #require(rig.timer.reservation).due
        try rig.fireTimer(scriptedReply("今日"))
        #expect(rig.log.contains(.correct) && field.doc.text == "今日")
    }

    @Test(arguments: [0, Int.max])
    func aNewReadingRetiresAnOldPollWhenLengthIsHidden(length: Int) throws {
        let rig = try CoreRig(live: true)
        let poll = Reply.Callback(action: .correction, generation: 1, reading: "きょ",
                                  delayMilliseconds: 90, automaticLiveCorrection: true)
        try rig.key(.character, scriptedReply("きょ", callback: poll, live: true))
        let old = try #require(rig.timer.reservation)
        let request = try #require(rig.requests.last)
        #expect(!request.immediateLiveConversion)
        rig.document.reportedLength = length
        try rig.key(.character, scriptedReply("今日", live: true))
        #expect(rig.requests.last?.immediateLiveConversion == true)
        let expected = rig.document.text
        let commits = rig.session.commits
        rig.clearLog()
        rig.clock = old.due
        // Writing the new mark retires the reservation in Core. The host
        // may still deliver the already armed one-shot timer. Exercise its
        // actual closure so the host, too, consumes it before delivery.
        #expect(rig.core.reservation == nil)
        if let timer = rig.timer.reservation {
            try #require(timer.notice == old.notice)
            try rig.fireTimer()
        } else {
            try rig.notify(.correctionDue(old.notice))
        }
        let late = scriptedReply("旧", callback: poll, live: true)
        try rig.notify(.completed(request.token, .server(request.id, .replied(late))))
        #expect(rig.writes.isEmpty && rig.requests.isEmpty && rig.timer.reservation == nil)
        #expect(rig.document.text == expected && rig.session.commits == commits)
    }
}
