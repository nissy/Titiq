// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// Candidates, drawing and tools from the integrated version (#223, group 3).
struct ToolAndDisplayTests {
    enum Selection: CaseIterable { case caretOnly, unreadable, noRangeAnswer }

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
            }
            let rig = try CoreRig(doc, live: live)
            if viaKey {
                var reply = scriptedReply(nil)
                reply.launchToolMode = ExternalAction.wordRegister
                #expect(try rig.key(.other, reply) == .consumed, "\(selection)")
            } else {
                try rig.notify(.registerWord(rig.owner))
            }
            #expect(rig.launches == [CoreRig.Launch(mode: 3, selection: nil)], "\(selection)")
        }
    }

    enum ProtectionStart: CaseIterable { case already, duringSelectionRead }

    // ProtectionStopsFurtherQueries: protection, from the start or from inside
    // the selection query, opens the word register empty. The model reads its
    // selection apart from the adapter (#268), so the queries are counted on
    // the adapter below.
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
            #expect(rig.launches == [CoreRig.Launch(mode: 3, selection: nil)], "\(start)")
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
        case .duringSelectionRead: doc.onSelectedRangeRead = { doc.onSelectedRangeRead = nil; doc.secure = true }
        case .duringTextRead: doc.onTextRead = { doc.onTextRead = nil; doc.secure = true }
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
        #expect(rig.presentedEdits.last == edit)
        try rig.notify(.toolResult(rig.owner, scriptedReply(commit: "新", consumed: nil)))
        try #require(rig.document.text == "前新後" && rig.document.mark == nil)
        #expect(rig.presentedEdits.last == .some(nil))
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
        try #require(doc.mark == 1..<4 && rig.page != nil)
        let ended = try #require(rig.core.phase.mark?.version.edit)
        doc.secure = secure
        doc.mark = nil
        let shown = rig.presentedEdits.count
        rig.clearLog()
        try rig.key(.character, scriptedReply("あ", live: live))
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        let reset = try #require(rig.log.firstIndex(of: .reset))
        let key = try #require(rig.log.firstIndex(of: .key))
        #expect(reset < key)
        // Every display after it belongs to the new edit, never the ended one.
        let next = try #require(rig.core.phase.mark?.version.edit)
        #expect(next != ended)
        #expect(!rig.presentedEdits[shown...].isEmpty)
        #expect(rig.presentedEdits[shown...].allSatisfy { $0 == next })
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
        let open = CoreRig.Launch(mode: 3, selection: nil)
        switch when {
        case .duringSelectionRead:
            // Another word register request while one is opening is the same
            // opening: a second launch would only bring the running tool
            // forward without its selection.
            rig.duringSelectionRead = { try $0.notify(.registerWord($0.owner)) }
            try rig.notify(.registerWord(rig.owner))
            #expect(rig.launches == [CoreRig.Launch(mode: 3, selection: "日本")])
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
