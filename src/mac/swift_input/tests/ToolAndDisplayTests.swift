// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
import TitiqReplyFixture
@testable import TitiqInput

// Candidates, drawing and tools from the integrated version (#223, group 3).
struct ToolAndDisplayTests {
    enum Selection: CaseIterable { case caretOnly, unreadable, noRangeAnswer, movedDuringRead, protectedDuringRead }

    // UnavailableTextOpensEmpty: with no readable selected text, the word
    // register still opens once, and empty.
    @MainActor
    @Test(arguments: [false, true], [false, true])
    func wordRegisterOpensEmptyWithoutReadableText(live: Bool, viaKey: Bool) throws {
        for selection in Selection.allCases {
            let doc = FakeDocument("前日本後", selection: selection == .caretOnly ? 1..<1 : 1..<3)
            switch selection {
            case .caretOnly: break
            case .unreadable: doc.readable = false
            case .noRangeAnswer: doc.reportedSelection = .unavailable
            case .movedDuringRead, .protectedDuringRead: break
            }
            let rig = try CoreRig(doc, live: live)
            var interrupted = false
            if selection == .movedDuringRead || selection == .protectedDuringRead {
                doc.onTextRead = { [unowned doc] in
                    guard doc.readSpans.last?.native == NSRange(location: 1, length: 2) else { return }
                    doc.onTextRead = nil
                    interrupted = true
                    if selection == .movedDuringRead { doc.selection = 2..<3 } else { doc.secure = true }
                }
            }
            if viaKey {
                var reply = scriptedReply(nil)
                reply.launchTool = .wordRegister
                #expect(try rig.key(.other, reply) == .consumed, "\(selection)")
            } else {
                try rig.notify(.registerWord(rig.owner))
            }
            #expect(interrupted == (selection == .movedDuringRead || selection == .protectedDuringRead))
            #expect(doc.protectedReads == 0)
            #expect(rig.launches == [CoreRig.Launch(tool: .wordRegister, selection: nil)], "\(selection)")
        }
    }

    // #226, old 3247. The Objective-C client raises inside the host call.
    @MainActor
    @Test func anExceptionWhileReadingTheSelectionSuppliesNoWord() {
        let client = TitiqRaisingTextClient()
        client.document = "前日本後"
        client.selection = NSRange(location: 1, length: 2)
        client.limit = 1
        let host = HostAdapter(capabilities: [.selectedRange]) { false }
        let result = host.selection(client, protection: .normal) { true }
        #expect(result == .unavailable)
        #expect(client.reads.map(\.rangeValue) == [client.selection])
    }

    enum ProtectionStart: CaseIterable { case already, duringSelectionRead }

    // ProtectionStopsFurtherQueries: protection, from the start or from inside
    // the selection query, opens the word register empty. The queries are
    // counted stage by stage on the adapter below.
    @MainActor
    @Test(arguments: [false, true], [false, true])
    func protectionOpensTheWordRegisterEmpty(live: Bool, withMark: Bool) throws {
        for start in ProtectionStart.allCases {
            let doc = FakeDocument("前日本後", selection: 1..<3)
            let rig = try CoreRig(doc, live: live)
            if withMark {
                try rig.key(.character, scriptedReply("仮", live: live))
                try #require(doc.mark != nil)
            }
            switch start {
            case .already: doc.secure = true
            case .duringSelectionRead: rig.duringSelectionRead = { _ in doc.secure = true }
            }
            try rig.notify(.registerWord(rig.owner))
            #expect(rig.launches == [CoreRig.Launch(tool: .wordRegister, selection: nil)], "\(start)")
        }
    }

    enum AdapterProtection: CaseIterable { case already, duringSelectionRead, duringTextRead }

    // ProtectionStopsFurtherQueries on the adapter: each query stops at the one
    // where protection started, and the selection is not used.
    @MainActor
    @Test(arguments: AdapterProtection.allCases)
    func selectionQueriesStopWhereProtectionStarts(start: AdapterProtection) {
        let doc = FakeDocument("前日本後", selection: 1..<3)
        let host = HostAdapter(capabilities: doc.capabilities) { doc.secure }
        switch start {
        case .already: doc.secure = true
        case .duringSelectionRead:
            doc.onSelectedRangeRead = { [unowned doc] in doc.onSelectedRangeRead = nil; doc.secure = true }
        case .duringTextRead:
            doc.onTextRead = { [unowned doc] in doc.onTextRead = nil; doc.secure = true }
        }
        let answer = host.selection(DocumentClient(doc), protection: .normal) { true }
        #expect(answer == (start == .already ? .forbidden : .unavailable))
        #expect(doc.selectedRangeReads == (start == .already ? 0 : 1))
        #expect(doc.textReads == (start == .duringTextRead ? 1 : 0))
    }

    // WritingDirectionFollowsTheRemainingMark: a tool result that commits the
    // mark ends its edit, so no later display or request keeps its direction.
    @MainActor
    @Test(arguments: [false, true])
    func toolResultCommitEndsTheEditForDirection(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("かり", live: live))
        let edit = try #require(rig.core.phase.mark?.version.edit)
        #expect(rig.display.edits.last == edit)
        try rig.notify(.toolResult(rig.owner, scriptedReply(commit: "新", consumed: nil)))
        try #require(rig.document.text == "前新後" && rig.document.mark == nil)
        #expect(rig.display.edits.last == .some(nil))
        try rig.key(.character, scriptedReply("あ", live: live))
        #expect(rig.requests.last?.edit == nil)
        #expect(rig.core.phase.mark?.version.edit != edit)
    }

    // PositionZeroAfterACommitIsNothingBefore: at the start of another field,
    // the text before the caret is empty, not unknown.
    @MainActor
    @Test(arguments: [false, true])
    func startOfAFieldHasNothingBefore(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("日本", live: live))
        try rig.key(.return, scriptedReply(commit: "日本"))
        try #require(rig.document.text == "前日本後")
        try rig.activate(FakeDocument("", selection: 0..<0))
        try rig.key(.character, scriptedReply("あ", live: live))
        guard case .normal(let preceding, _) = try #require(rig.requests.last).context.text else {
            Issue.record("the key was sent without the text before the caret")
            return
        }
        #expect(preceding == "")
        // With a correction answered, its text before the caret is empty too.
        let field = FakeDocument("", selection: 0..<0)
        let settings = InputSettings(mode: .hiragana, liveConversion: live, correctionContext: true,
                                     yenAsBackslash: false)
        let context = rig.host.context(DocumentClient(field), settings: settings, correctionLength: 24) { true }
        #expect(context?.text == .normal(preceding: "", correctionPreceding: ""))
    }

    // SameFieldEndedMarkDoesNotRedrawCandidates: when the application ends the
    // mark itself, the next operation resets the conversion once before its
    // key, and never shows the ended edit again. The display is replaced when
    // the key finishes. The ended text stays as written.
    @MainActor
    @Test(arguments: [false, true], [false, true])
    func markEndedByTheApplicationResetsOnceBeforeTheNextKey(live: Bool, secure: Bool) throws {
        let page = CandidatePage(category: .conversion, rows: [
            CandidateRow(index: 0, id: 1, value: "今日", pinned: nil, pinEligible: nil)
        ], focusedIndex: 0, total: 1, pageSize: 9, position: 0)
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("きょう", candidates: page, live: live))
        try #require(doc.mark == 1..<4 && rig.display.page != nil)
        let ended = try #require(rig.core.phase.mark?.version.edit)
        doc.secure = secure
        doc.mark = nil
        let shown = rig.display.edits.count
        rig.clearLog()
        try rig.key(.character, scriptedReply("あ", live: live))
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        let reset = try #require(rig.log.firstIndex(of: .reset))
        let key = try #require(rig.log.firstIndex(of: .key))
        #expect(reset < key)
        // Every display after it belongs to the new edit, never the ended one.
        let next = try #require(rig.core.phase.mark?.version.edit)
        #expect(next != ended)
        #expect(!rig.display.edits[shown...].isEmpty)
        #expect(rig.display.edits[shown...].allSatisfy { $0 == next })
        // The ended text stays as written; the next key starts at the caret.
        #expect(doc.text == "前きょうあ後" && doc.mark == 4..<5)
    }

    enum Unavailable: CaseIterable { case duringSelectionRead, duringSend, inactive, otherOwner }

    // #269: a word register request that no operation can take still opens
    // once, empty, without reading the field or changing the operation under
    // way (InactiveOrChangedFieldsCannotSupplyAWord; the integrated version
    // always opened it).
    @MainActor
    @Test(arguments: [false, true], Unavailable.allCases)
    func wordRegisterOpensEmptyWhenNoOperationCanTakeIt(live: Bool, when: Unavailable) throws {
        let doc = FakeDocument("前日本後", selection: 1..<3)
        let rig = try CoreRig(doc, live: live)
        let open = CoreRig.Launch(tool: .wordRegister, selection: nil)
        switch when {
        case .duringSelectionRead:
            // Another word register request while one is opening is the same
            // opening: a second launch would only bring the running tool
            // forward without its selection.
            rig.duringSelectionRead = { try $0.notify(.registerWord($0.owner)) }
            try rig.notify(.registerWord(rig.owner))
            #expect(rig.launches == [CoreRig.Launch(tool: .wordRegister, selection: "日本")])
        case .duringSend:
            rig.duringSend = { try $0.notify(.registerWord($0.owner)) }
            try rig.key(.character, scriptedReply("あ", live: live))
            #expect(rig.launches == [open])
            #expect(doc.text == "前あ後" && doc.mark == 1..<2)
        case .inactive:
            try rig.deactivate()
            let reads = (doc.selectionReads, doc.textReads)
            try rig.notify(.registerWord(rig.owner))
            #expect(rig.launches == [open])
            #expect(doc.selectionReads == reads.0 && doc.textReads == reads.1)
        case .otherOwner:
            let previous = rig.owner
            let other = FakeDocument("別", selection: 0..<1)
            try rig.activate(other)
            let reads = (doc.selectionReads, doc.textReads, other.selectionReads, other.textReads)
            try rig.notify(.registerWord(previous))
            #expect(rig.launches == [open])
            #expect(doc.selectionReads == reads.0 && doc.textReads == reads.1)
            #expect(other.selectionReads == reads.2 && other.textReads == reads.3)
        }
    }
}

// #317: a tool result that arrives while a key is under way, or while a mark
// waits for recovery, is dropped (Core.receive, .toolResult). It writes
// nothing, and the next key ends exactly as it does without the result.
extension ToolAndDisplayTests {
    enum RejectedToolResult: CaseIterable { case duringSend, duringWrite, recovering }

    struct Outcome: Equatable {
        let text: String
        let marked: String?
        let log: [CoreRig.Action]
    }

    @MainActor
    @Test(arguments: [false, true], RejectedToolResult.allCases)
    func rejectedToolResultLeavesTheNextKeyAsWithout(live: Bool, arrival: RejectedToolResult) throws {
        let with = try nextKey(live: live, arrival: arrival, deliver: true)
        let without = try nextKey(live: live, arrival: arrival, deliver: false)
        #expect(with == without)
        #expect(!(with?.text.contains("新") ?? true))
    }

    // The control of .recovering (#356): set up the same way, a result that
    // arrives once the next key ended the recovery is written. Only the
    // recovery refused it.
    @MainActor
    @Test(arguments: [false, true])
    func toolResultAfterTheRecoveryIsWritten(live: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.nextWriteUnconfirmed = true
        try rig.key(.character, scriptedReply("にほん", live: live))
        guard case .recovering = rig.core.phase else { Issue.record("no recovery \(rig.log)"); return }
        try rig.key(.character, scriptedReply("にほんご", live: live))
        if case .recovering = rig.core.phase { Issue.record("still recovering \(rig.log)"); return }
        let before = rig.writes.count
        try rig.notify(.toolResult(rig.owner, scriptedReply(commit: "新", consumed: nil)))
        #expect(rig.writes.count > before)
        #expect(rig.document.text.contains("新") && rig.document.mark == nil, "\(rig.document.text)")
    }

    @MainActor
    private func nextKey(live: Bool, arrival: RejectedToolResult, deliver: Bool) throws -> Outcome? {
        let rig = try CoreRig(live: live)
        var delivered = 0
        let result: CoreRig.Hook = { driver in
            guard deliver, delivered == 0 else { return }
            delivered += 1
            let before = (driver.writes.count, driver.document.text)
            try driver.notify(.toolResult(driver.owner, scriptedReply(commit: "新", consumed: nil)))
            #expect(driver.writes.count == before.0 && driver.document.text == before.1, "\(arrival)")
        }
        switch arrival {
        case .duringSend: rig.duringSend = result
        case .duringWrite: rig.duringWrite = result
        case .recovering: rig.nextWriteUnconfirmed = true
        }
        try rig.key(.character, scriptedReply("にほん", live: live))
        rig.duringSend = nil
        rig.duringWrite = nil
        if arrival == .recovering {
            guard case .recovering = rig.core.phase else { Issue.record("no recovery \(rig.log)"); return nil }
            try result(rig)
        }
        #expect(delivered == (deliver ? 1 : 0), "\(arrival)")
        rig.clearLog()
        // The key that finishes an interrupted mark is not sent (#435).
        try rig.key(.return, arrival == .recovering ? nil : scriptedReply(commit: "日本", live: live))
        return Outcome(text: rig.document.text, marked: rig.document.markedText, log: rig.log)
    }
}

@MainActor
extension ToolAndDisplayTests: RecoveryFixture {
    // Old 2084. A mode notification returns after the next field has
    // already requested a correction. Only the new field should change.
    @Test(arguments: [false, true])
    func returningFromModeDisplayKeepsTheNewFieldsCorrection(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let first = rig.document
        let other = FakeDocument("別欄")
        let callback = try #require(Reply(TitiqCorrectionReply("かいぎ")).callback)
        rig.holding.duringModeDisplay = { driver in
            do {
                try driver.activate(other)
                try driver.key(.kana)
                if !live { try driver.key(.character, scriptedReply("かいぎ")) }
                try driver.key(live ? .character : .space, scriptedReply("かいぎ", callback: callback))
            } catch { Issue.record(error) }
        }
        try rig.notify(.mode(rig.owner, .direct))
        let pending = try #require(rig.timer.reservation)
        #expect(rig.document === other && pending.notice.token.owner == rig.owner)
        rig.clock = pending.due
        try rig.fireTimer(scriptedReply("会議"))
        #expect(first.text == "前後" && first.mark == nil)
        #expect(other.text == "別会議欄" && other.mark == 1..<3)
        #expect(rig.log.filter { $0 == .correct }.count == 1)
    }

    enum ReturnDuringRead: CaseIterable { case caretMark, same, changed, suspended }

    // Old 2243. The field can activate again while answering the first
    // activation. Matching positions alone cannot identify the reading.
    @Test(arguments: [false, true], ReturnDuringRead.allCases)
    func resumingCorrectionRechecksTheReading(live: Bool, route: ReturnDuringRead) throws {
        let rig = try waiting(live: live, reading: "かいぎ")
        let doc = rig.document
        let old = try #require(rig.timer.reservation)
        try rig.deactivate()
        if route == .caretMark {
            doc.reportedMark = .reportedMark(location: 4, length: 3)
            doc.onReplaced = { [weak doc] _, _ in doc?.reportedMark = nil }
        } else {
            doc.onTextRead = { [unowned doc, unowned rig] in
                doc.onTextRead = nil
                do {
                    if route == .changed { try doc.replace("あした", at: 1..<4, cursor: 3..<3) }
                    if route == .suspended { try rig.deactivate() } else { try rig.activate(doc) }
                } catch { Issue.record(error) }
            }
        }
        defer { doc.onTextRead = nil }
        try rig.activate(doc)
        try #require(doc.onTextRead == nil)
        if route == .suspended {
            try #require(!rig.core.active)
            try rig.activate(doc)
        }
        rig.clock = old.due
        try rig.notify(.correctionDue(old.notice))
        #expect(!rig.log.contains(.correct))
        if route == .changed {
            #expect(rig.timer.reservation == nil && rig.writes.isEmpty)
            #expect(doc.text == "前あした後" && doc.mark == 1..<4)
            return
        }
        let resumed = try #require(rig.timer.reservation)
        #expect(resumed.notice.token.owner == rig.owner && resumed.due == old.due)
        try rig.fireTimer(scriptedReply("会議"))
        try rig.notify(.correctionDue(resumed.notice))
        #expect(rig.log.filter { $0 == .correct }.count == 1)
        #expect(doc.text == "前会議後" && doc.mark == 1..<3)
    }

    // Old 3690. A result for A loses its destination during the host
    // query. Neither the result nor a late hide may reach B's new list.
    @Test(arguments: [false, true])
    func interruptedToolResultPreservesTheNewFieldsCandidates(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let first = rig.document
        let other = FakeDocument("別欄")
        rig.beforeWrite = { [unowned first] driver in
            first.onMarkRead = { [unowned first, unowned driver] in
                first.onMarkRead = nil
                do {
                    try driver.activate(other)
                    let page = samplePage(.conversion, ["新"], focus: 0)
                    try driver.key(.character, scriptedReply("しん", candidates: page, live: live))
                } catch { Issue.record(error) }
            }
        }
        defer { first.onMarkRead = nil }
        try rig.notify(.toolResult(rig.owner, scriptedReply(commit: "補", consumed: nil)))
        #expect(rig.document === other && first.text == "前後" && first.mark == nil)
        #expect(other.text == "別しん欄" && other.mark == 1..<3)
        #expect(rig.display.page?.candidates.rows.first?.value == "新")
        #expect(!rig.log.contains(.commit))
    }
}
