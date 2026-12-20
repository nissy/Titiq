// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

func samplePage(_ category: CandidateCategory, _ values: [String], focus: UInt32) -> CandidatePage {
    let rows = values.enumerated().map { index, value in
        CandidateRow(index: UInt32(index), id: Int32(index), value: value, pinned: nil, pinEligible: nil)
    }
    return CandidatePage(category: category, rows: rows, focusedIndex: focus,
                         total: UInt32(rows.count), pageSize: 9, position: 0)
}

private extension MatrixCase {
    // Fixed visible inputs. The script does not rank candidates or infer how
    // Session should interpret the key. Confirm actual conversion separately.
    var initialMark: String? {
        switch id {
        case .direct, .rowA: nil
        case .rowB, .rowC: "あ"
        case .rowD: "会議"
        case .rowE: "きょうは"
        case .rowF: "よろしくお願いします"
        case .rowR: "nihon"
        case .rowRReady: "にほん"
        case .rowRC: "日本"
        }
    }

    @MainActor func makeRig(firstChoice: Bool) throws -> CoreRig {
        let start = setup.selectionStart
        let doc = FakeDocument(setup.document, selection: start..<(start + setup.selectionLength))
        let rig = try CoreRig(doc, mode: setup.mode, live: live)
        var roman = ""
        for letter in setup.roman {
            roman.append(letter)
            let mark: String
            switch roman {
            case "a": mark = "あ"
            case "kyouha": mark = live ? "今日は" : "きょうは"
            case "kaigi": mark = "会議"
            case "yoroshiku": mark = "よろしく"
            default: mark = roman
            }
            try rig.key(.character, scriptedReply(mark), character: String(letter))
        }
        for (index, step) in setup.steps.enumerated() {
            switch step {
            case .reconvert:
                try rig.notify(.reedit(rig.owner), reply: scriptedReply("nihon"))
            case .tab:
                let page = samplePage(.prediction, ["よろしくお願いします", "宜しく"], focus: 0)
                try rig.key(.tab, scriptedReply("よろしくお願いします", candidates: page))
            case .space:
                if id == .rowE && firstChoice && index > 0 { continue }
                let values = id == .rowE ? ["今日は", "きょうは", "京は"] : ["日本", "二本"]
                let focus = id == .rowE ? index : 0
                let page = samplePage(.conversion, values, focus: UInt32(focus))
                try rig.key(.space, scriptedReply(values[focus], candidates: page))
            case .escape:
                try rig.key(.escape, scriptedReply("にほん"))
            }
        }
        let expected = firstChoice ? "今日は" : initialMark
        try #require(doc.markedText == expected)
        try #require(doc.text == "前" + (expected ?? "") + "後")
        try #require(rig.core.mode == setup.mode)
        if let required = setup.requiredCandidate {
            let category: CandidateCategory = required == .prediction ? .prediction : .conversion
            let page = try #require(rig.display.page?.candidates)
            try #require(page.category == category)
            try #require(page.focusedIndex == (id == .rowE && !firstChoice ? 1 : 0))
        }
        rig.clearLog()
        return rig
    }
}

// Session replies are inputs. The assertions exercise real Core routing,
// write order and independent application state, not conversion or learning.
@MainActor
struct MatrixReplayTests {
    @Test(arguments: try MatrixCase.load())
    func coreWithScriptedClient(_ item: MatrixCase) throws {
        try exercise(item)
        if item.variants.contains(.initialListSetting) { try exercise(item, list: true) }
        if item.variants.contains(.firstChoiceAndSecondChoiceWithI) {
            try exercise(item, firstChoice: true, character: "i")
            try exercise(item, character: "i")
        }
    }

    private func exercise(_ item: MatrixCase, list: Bool = false,
                          firstChoice: Bool = false, character: String = "a") throws {
        let rig = try item.makeRig(firstChoice: firstChoice)
        let doc = rig.document
        let old = firstChoice ? "今日は" : (item.initialMark ?? "")
        let kana = character == "i" ? "い" : "あ"
        var result: String?
        var mark: String?
        var page: CandidatePage?
        switch item.expectedAction {
        case .delegate:
            let response = item.id == .direct ? nil : scriptedReply(consumed: false)
            let answer = try rig.key(item.key, response)
            #expect(answer == .passThrough)
            #expect(rig.requests.count == (item.id == .direct ? 0 : 1))
            #expect(rig.writes.isEmpty)
            #expect(rig.log.suffix(2).elementsEqual([.finish(.passThrough), .delegate]))
            let expected: (String, Int)
            switch item.key {
            case .character: expected = ("前a後", 2)
            case .space: expected = ("前 後", 2)
            case .return: expected = ("前\n後", 2)
            case .delete: expected = ("後", 0)
            case .escape: expected = ("前後", 1)
            case .kana, .eisu, .other, .directCommand, .backslash, .shiftCharacter, .tab, .arrow, .unmapped:
                throw CoreRig.Failure.unexpectedCommand
            }
            #expect(doc.text == expected.0)
            #expect(doc.selection == expected.1..<expected.1)
            #expect(doc.mark == nil)
            return
        case .direct, .halfASCII, .hiragana:
            let target: InputMode = item.expectedAction == .direct ? .direct :
                (item.expectedAction == .halfASCII ? .halfASCII : .hiragana)
            let answer = try rig.key(item.key)
            #expect(answer == .consumed)
            #expect(rig.core.mode == target)
            #expect(doc.markedText == item.initialMark)
            #expect(doc.text == "前" + old + "後")
            #expect(!rig.log.contains(.commit))
            #expect(!rig.log.contains(.key))
            if item.setup.mode == target { #expect(rig.requests.isEmpty) }
            if item.variants.contains(.nextCharacter) {
                rig.clearLog()
                try rig.key(.character, scriptedReply(old + "a", mode: .halfASCII))
                #expect(rig.requests.first?.context.settings.mode == .halfASCII)
                #expect(doc.markedText == old + "a")
                #expect(doc.text == "前" + old + "a後")
            }
            return
        case .start: mark = kana
        case .append, .resume: mark = old + kana
        case .commitThenStart: result = old; mark = kana
        case .insertSpace: result = "　"
        case .convert, .convertAndList, .reconvert:
            let values = item.id == .rowR || item.id == .rowRReady ? ["日本", "二本"] : ["亜", "阿"]
            mark = values[0]
            if list || item.expectedAction != .convert {
                page = samplePage(.conversion, values, focus: 0)
            }
        case .list:
            mark = "会議"
            page = samplePage(.conversion, ["会議", "懐疑"], focus: 0)
        case .nextCandidate:
            let values = item.id == .rowRC ? ["日本", "二本"] : ["今日は", "きょうは", "京は"]
            mark = values.last
            page = samplePage(.conversion, values, focus: UInt32(values.count - 1))
        case .nextPrediction:
            mark = "宜しく"
            page = samplePage(.prediction, ["よろしくお願いします", "宜しく"], focus: 1)
        case .commitAll: result = old
        case .backspace: mark = old.count > 1 ? String(old.dropLast()) : nil
        case .deleteReading: mark = item.id == .rowD ? "かい" : (item.id == .rowRC ? "にほ" : "きょう")
        case .deleteInput: mark = "よろし"
        case .cancel: break
        case .reading: mark = item.id == .rowD ? "かいぎ" : (item.id == .rowRC ? "にほん" : "きょうは")
        case .typedInput: mark = "よろしく"
        case .original: result = "nihon"
        }
        let previousEdit = rig.core.phase.mark?.version.edit
        let reply = scriptedReply(mark, commit: result, candidates: page,
                                  replayKeyAfterCommit: item.expectedAction == .commitThenStart ? true : nil)
        let answer = try rig.key(item.key, reply, character: character)
        #expect(answer == .consumed)
        try checkEdit(item.expectedAction, before: previousEdit, after: rig.core.phase.mark?.version.edit)
        checkResult(rig, in: doc, result: result, mark: mark, page: page)
        if item.variants.contains(.firstChoiceAndSecondChoiceWithI) && character == "i" {
            try finishSecondI(rig, original: old, live: item.live)
        }
    }

    private func checkResult(_ rig: CoreRig, in doc: FakeDocument, result: String?,
                             mark: String?, page: CandidatePage?) {
        let prefix = "前" + (result ?? "")
        let end = prefix.utf16.count + (mark ?? "").utf16.count
        #expect(doc.text == prefix + (mark ?? "") + "後")
        #expect(doc.mark == mark.map { _ in prefix.utf16.count..<end })
        #expect(doc.selection == end..<end)
        #expect(rig.core.mode == .hiragana)
        var expected: [CoreRig.Action] = [.key]
        if result != nil { expected += [.permit, .commit] }
        if result == nil || mark != nil { expected += [.permit, .mark] }
        expected.append(.finish(.consumed))
        let actions = rig.log.filter { ![.observe, .check, .show, .hide, .displayMode].contains($0) }
        #expect(actions == expected)
        #expect(rig.display.page?.candidates.category == page?.category)
        #expect(rig.display.page?.candidates.focusedIndex == page?.focusedIndex)
        #expect(rig.display.page?.candidates.rows.map(\.value) == page?.rows.map(\.value))
    }

    private func checkEdit(_ action: MatrixCase.Action, before: EditID?, after: EditID?) throws {
        switch action {
        case .start:
            #expect(before == nil)
            #expect(after != nil)
        case .append, .resume, .commitThenStart:
            let previous = try #require(before)
            let current = try #require(after)
            #expect((current != previous) == (action == .commitThenStart))
        case .delegate, .insertSpace, .convert, .convertAndList, .list, .nextCandidate,
             .nextPrediction, .reconvert, .commitAll, .backspace, .deleteReading, .deleteInput,
             .cancel, .reading, .typedInput, .original, .direct, .halfASCII, .hiragana:
            break
        }
    }

    private func finishSecondI(_ rig: CoreRig, original old: String, live: Bool) throws {
        let doc = rig.document
        let edit = try #require(rig.core.phase.mark?.version.edit)
        let second = try rig.press(.text("い"), character: "i")
        #expect(second == .consumed)
        #expect(rig.core.phase.mark?.version.edit == edit)
        #expect(doc.text == "前" + old + "いい後")
        #expect(doc.markedText == (live ? old + "いい" : "いい"))
        #expect(rig.log.filter { $0 == .commit }.count == (live ? 0 : 1))
        let enter = try rig.press(.enter)
        #expect(enter == .consumed)
        #expect(doc.text == "前" + old + "いい後")
        #expect(doc.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == (live ? 1 : 2))
        #expect(rig.display.page == nil)
    }
}

extension MatrixReplayTests {
    @Test(arguments: [false, true], [CandidateCategory.conversion, .prediction])
    func focusedPageWithoutPreedit(live: Bool, category: CandidateCategory) throws {
        let rig = try CoreRig(live: live)
        let choices = category == .prediction ? ["ありがとう", "ありがたい"] : ["abc"]
        let initial = samplePage(category, choices, focus: 0)
        let answer = try rig.key(category == .prediction ? .tab : .space, scriptedReply(candidates: initial))
        #expect(answer == .consumed)
        #expect(rig.display.page?.candidates.category == category)
        #expect(rig.display.page?.candidates.focusedIndex == 0)
        #expect(rig.display.page?.candidates.rows.map(\.value) == choices)
        if category == .prediction {
            let next = samplePage(.prediction, ["abc", "def"], focus: 1)
            let moved = try rig.key(.arrow, scriptedReply(candidates: next))
            #expect(moved == .consumed)
            #expect(rig.display.page?.candidates.category == .prediction)
            #expect(rig.display.page?.candidates.focusedIndex == 1)
            #expect(rig.display.page?.candidates.rows.map(\.value) == ["abc", "def"])
        }
        let cleared = try rig.key(.escape, scriptedReply())
        #expect(cleared == .consumed)
        #expect(rig.display.page == nil)
        #expect(rig.log.filter { $0 == .hide }.count == 1)
        #expect(rig.writes.isEmpty)
        #expect(rig.document.text == "前後")
        #expect(rig.document.selection == 1..<1)
    }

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
