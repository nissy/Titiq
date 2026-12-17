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
    // the selection query, opens the word register empty and reads no text.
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
            #expect(doc.protectedReads == 0, "\(start)")
        }
        // The adapter itself asks nothing once protection has started.
        let doc = FakeDocument("前日本後", selection: 1..<3)
        doc.secure = true
        let host = HostAdapter(capabilities: doc.capabilities) { doc.secure }
        let ranges = doc.selectedRangeReads
        #expect(host.selection(DocumentClient(doc), protection: .normal) { true } == .forbidden)
        #expect(doc.selectedRangeReads == ranges && doc.textReads == 0)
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
    }

    // SameFieldEndedMarkDoesNotRedrawCandidates: when the application ends the
    // mark itself, the next operation resets the conversion once and hides the
    // candidates before anything else. The ended text stays as written.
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
        doc.secure = secure
        doc.mark = nil
        rig.clearLog()
        try rig.key(.character, scriptedReply("あ", live: live))
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        let reset = try #require(rig.log.firstIndex(of: .reset))
        let key = try #require(rig.log.firstIndex(of: .key))
        #expect(reset < key)
        // The candidates of the ended edit are not shown again.
        #expect(rig.page == nil)
        #expect(doc.text.hasPrefix("前きょう"))
        #expect(doc.protectedReads == 0)
    }
}
