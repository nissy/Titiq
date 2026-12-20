// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// What a click on a displayed candidate may do: only in the field that shows
// it, under that field's protection.
@MainActor
struct CandidateActionTests {
    private typealias PresentedAction = (token: Token, action: CandidateAction)

    private func show(_ page: CandidatePage, in rig: CoreRig, live: Bool,
                      action kind: CandidateAction.Kind) throws -> PresentedAction {
        try rig.key(.character, scriptedReply("きょう", candidates: page, live: live))
        let page = try #require(rig.display.page)
        try #require(page.token.owner == rig.owner)
        let choice = try #require(page.candidates.rows.first)
        let action = CandidateAction(list: page.list, kind: kind, category: try #require(page.candidates.category),
                                     id: try #require(choice.id), value: choice.value)
        return (page.token, action)
    }

    private func checkDelayedActions(in rig: CoreRig, old: PresentedAction, current: PresentedAction) throws {
        try #require(current.token.owner.controller == old.token.owner.controller)
        try #require(current.token.owner.activation != old.token.owner.activation)
        try #require(current.action.list != old.action.list)
        try #require(current.action.category == old.action.category)
        try #require(current.action.id == old.action.id)
        try #require(current.action.value == old.action.value)
        let oldOwnerOnly = Token(owner: old.token.owner, operation: current.token.operation, edit: current.token.edit)
        let delayed: [Event.Kind] = [
            .candidate(old.token, old.action),
            .candidate(oldOwnerOnly, current.action),
            .candidate(current.token, old.action)
        ]
        for event in delayed {
            try rig.notify(event)
            #expect(rig.log.isEmpty)
            #expect(rig.requests.isEmpty)
            #expect(rig.writes.isEmpty)
            #expect(rig.display.page?.token == current.token)
            #expect(rig.display.page?.list == current.action.list)
            #expect(rig.core.candidate?.0 == current.action.list)
            #expect(rig.document.text == "前きょう後")
            #expect(rig.document.mark == 1..<4)
        }
    }

    @Test(arguments: [false, true], [CandidateAction.Kind.select, .highlight, .submit, .pin, .unpin])
    func candidateActionBelongsToTheCurrentField(live: Bool, kind: CandidateAction.Kind) throws {
        try switchFields(live: live, kind: kind, deactivateFirst: true)
        try switchFields(live: live, kind: kind, deactivateFirst: false)
    }

    private func switchFields(live: Bool, kind: CandidateAction.Kind, deactivateFirst: Bool) throws {
        let first = FakeDocument()
        let second = FakeDocument()
        let rig = try CoreRig(first, live: live)
        let pin = kind == .pin || kind == .unpin
        let category: CandidateCategory = kind == .submit ? .suggestion : .conversion
        let row = CandidateRow(index: 0, id: 7, value: "今日",
                               pinned: pin ? kind == .unpin : nil, pinEligible: pin ? true : nil)
        let page = CandidatePage(category: category, rows: [row], focusedIndex: kind == .submit ? nil : 0,
                                 total: 1, pageSize: 9, position: 0)
        let old = try show(page, in: rig, live: live, action: kind)
        try rig.activate(second, deactivateFirst: deactivateFirst)
        let owner = rig.owner
        try #require(owner.field != old.token.owner.field)
        rig.clearLog()
        try rig.notify(.deactivate(old.token.owner))
        #expect(rig.core.active)
        #expect(rig.core.owner == owner)
        #expect(rig.log.isEmpty)
        let current = try show(page, in: rig, live: live, action: kind)
        rig.clearLog()
        try checkDelayedActions(in: rig, old: old, current: current)

        let text = pin ? "きょう" : "今日"
        let response = kind == .submit ? scriptedReply(commit: text) : scriptedReply(text)
        try rig.notify(.candidate(current.token, current.action), reply: response)
        try #require(rig.requests.count == 1)
        guard case .candidate(let sent) = rig.requests[0].kind else { throw CoreRig.Failure.unexpectedCommand }
        #expect(rig.requests[0].token.owner == owner)
        #expect(rig.requests[0].context.settings.liveConversion == live)
        #expect(sent.list == current.action.list)
        #expect(sent.kind == kind)
        #expect(sent.category == category)
        #expect(sent.id == 7)
        #expect(sent.value == "今日")
        #expect(first.text == "前きょう後")
        #expect(first.mark == 1..<4)
        #expect(second.text == "前" + text + "後")
        #expect(second.markedText == (kind == .submit ? nil : text))
        #expect(rig.log.filter { $0 == .commit }.count == (kind == .submit ? 1 : 0))
        #expect(rig.display.page == nil)
        if kind == .select || kind == .highlight {
            let enter = try rig.press(.enter)
            #expect(enter == .consumed)
            #expect(second.text == "前今日後")
            #expect(second.mark == nil)
            #expect(rig.log.filter { $0 == .commit }.count == 1)
        }
    }

    @Test(arguments: [false, true])
    func candidateClickUsesCurrentInputProtection(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let page = CandidatePage(category: .suggestion, rows: [
            CandidateRow(index: 0, id: 1, value: "二本", pinned: nil, pinEligible: nil)
        ], focusedIndex: nil, total: 1, pageSize: 9, position: 0)
        try rig.key(.character, scriptedReply("日本", candidates: page, live: live))
        let displayed = try #require(rig.display.page)
        let click = CandidateAction(list: displayed.list, kind: .submit, category: .suggestion, id: 1, value: "二本")
        let doc = rig.document
        let reads = doc.textReads
        let selections = doc.selectedRangeReads
        doc.secure = true
        rig.clearLog()
        try rig.notify(.candidate(displayed.token, click), reply: scriptedReply(consumed: false))
        try #require(rig.requests.count == 1)
        guard case .candidate(let sent) = rig.requests[0].kind else { throw CoreRig.Failure.unexpectedCommand }
        #expect(sent.kind == .submit)
        #expect(sent.category == .suggestion)
        #expect(sent.id == 1)
        #expect(rig.requests[0].context.text == .protected)
        #expect(doc.textReads == reads)
        #expect(doc.selectedRangeReads == selections)
        #expect(rig.writes.isEmpty)
        #expect(doc.text == "前日本後")
        #expect(doc.mark == 1..<3)
    }
}
