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
        for end in setup.roman.indices {
            let letter = String(setup.roman[end])
            try rig.key(.character, scriptedReply(typed(String(setup.roman[...end]))), character: letter)
        }
        for (index, step) in setup.steps.enumerated() where !(firstChoice && id == .rowE && index > 0) {
            try prepare(step, index: index, in: rig)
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

    private func typed(_ roman: String) -> String {
        switch roman {
        case "a": "あ"
        case "kyouha": live ? "今日は" : "きょうは"
        case "kaigi": "会議"
        case "yoroshiku": "よろしく"
        default: roman
        }
    }

    @MainActor private func prepare(_ step: Operation, index: Int, in rig: CoreRig) throws {
        switch step {
        case .reconvert:
            try rig.notify(.reedit(rig.owner), reply: scriptedReply("nihon"))
        case .tab:
            let page = samplePage(.prediction, ["よろしくお願いします", "宜しく"], focus: 0)
            try rig.key(.tab, scriptedReply("よろしくお願いします", candidates: page))
        case .space:
            let values = id == .rowE ? ["今日は", "きょうは", "京は"] : ["日本", "二本"]
            let focus = id == .rowE ? index : 0
            let page = samplePage(.conversion, values, focus: UInt32(focus))
            try rig.key(.space, scriptedReply(values[focus], candidates: page))
        case .escape:
            try rig.key(.escape, scriptedReply("にほん"))
        }
    }

    // What a key the IME takes leaves: text committed, the mark and the list.
    struct Outcome {
        var result: String?
        var mark: String?
        var page: CandidatePage?
    }

    // Actions with checks of their own: they leave no outcome to compare.
    static let checkedApart: Set<Action> = [.delegate, .direct, .halfASCII, .hiragana]

    // One row for each other action.
    func outcomes(old: String, kana: String, list: Bool) -> [Action: Outcome] {
        let converted = id == .rowR || id == .rowRReady ? ["日本", "二本"] : ["亜", "阿"]
        let first = samplePage(.conversion, converted, focus: 0)
        let next = id == .rowRC ? ["日本", "二本"] : ["今日は", "きょうは", "京は"]
        return [
            .start: Outcome(mark: kana),
            .append: Outcome(mark: old + kana),
            .resume: Outcome(mark: old + kana),
            .commitThenStart: Outcome(result: old, mark: kana),
            .insertSpace: Outcome(result: "　"),
            .convert: Outcome(mark: converted[0], page: list ? first : nil),
            .convertAndList: Outcome(mark: converted[0], page: first),
            .reconvert: Outcome(mark: converted[0], page: first),
            .list: Outcome(mark: "会議", page: samplePage(.conversion, ["会議", "懐疑"], focus: 0)),
            .nextCandidate: Outcome(mark: next.last,
                                    page: samplePage(.conversion, next, focus: UInt32(next.count - 1))),
            .nextPrediction: Outcome(mark: "宜しく",
                                     page: samplePage(.prediction, ["よろしくお願いします", "宜しく"], focus: 1)),
            .commitAll: Outcome(result: old),
            .backspace: Outcome(mark: old.count > 1 ? String(old.dropLast()) : nil),
            .deleteReading: Outcome(mark: [.rowD: "かい", .rowRC: "にほ"][id] ?? "きょう"),
            .deleteInput: Outcome(mark: "よろし"),
            .cancel: Outcome(),
            .reading: Outcome(mark: [.rowD: "かいぎ", .rowRC: "にほん"][id] ?? "きょうは"),
            .typedInput: Outcome(mark: "よろしく"),
            .original: Outcome(result: "nihon")
        ]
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

    @Test func everyActionIsChecked() throws {
        let rows = try #require(MatrixCase.load().first).outcomes(old: "", kana: "あ", list: false).keys
        #expect(MatrixCase.checkedApart.isDisjoint(with: rows))
        #expect(MatrixCase.checkedApart.union(rows) == Set(MatrixCase.Action.allCases))
    }

    private func exercise(_ item: MatrixCase, list: Bool = false,
                          firstChoice: Bool = false, character: String = "a") throws {
        let rig = try item.makeRig(firstChoice: firstChoice)
        switch item.expectedAction {
        case .delegate: return try checkDelegated(item, in: rig)
        case .direct: return try checkMode(.direct, item, in: rig)
        case .halfASCII: return try checkMode(.halfASCII, item, in: rig)
        case .hiragana: return try checkMode(.hiragana, item, in: rig)
        default: break
        }
        let old = firstChoice ? "今日は" : (item.initialMark ?? "")
        let outcomes = item.outcomes(old: old, kana: character == "i" ? "い" : "あ", list: list)
        let outcome = try #require(outcomes[item.expectedAction])
        let previousEdit = rig.core.phase.mark?.version.edit
        let reply = scriptedReply(outcome.mark, commit: outcome.result, candidates: outcome.page,
                                  replayKeyAfterCommit: item.expectedAction == .commitThenStart ? true : nil)
        let answer = try rig.key(item.key, reply, character: character)
        #expect(answer == .consumed)
        try checkEdit(item.expectedAction, before: previousEdit, after: rig.core.phase.mark?.version.edit)
        check(outcome, in: rig)
        if item.variants.contains(.firstChoiceAndSecondChoiceWithI) && character == "i" {
            try finishSecondI(rig, original: old, live: item.live)
        }
    }

    private func checkDelegated(_ item: MatrixCase, in rig: CoreRig) throws {
        let answer = try rig.key(item.key, item.id == .direct ? nil : scriptedReply(consumed: false))
        #expect(answer == .passThrough)
        #expect(rig.requests.count == (item.id == .direct ? 0 : 1))
        #expect(rig.writes.isEmpty)
        #expect(rig.log.suffix(2).elementsEqual([.finish(.passThrough), .delegate]))
        let left: [KeyKind: (text: String, caret: Int)] = [
            .character: ("前a後", 2), .space: ("前 後", 2), .return: ("前\n後", 2),
            .delete: ("後", 0), .escape: ("前後", 1)
        ]
        let expected = try #require(left[item.key])
        #expect(rig.document.text == expected.text)
        #expect(rig.document.selection == expected.caret..<expected.caret)
        #expect(rig.document.mark == nil)
    }

    private func checkMode(_ target: InputMode, _ item: MatrixCase, in rig: CoreRig) throws {
        let (doc, old) = (rig.document, item.initialMark ?? "")
        let answer = try rig.key(item.key)
        #expect(answer == .consumed)
        #expect(rig.core.mode == target)
        #expect(doc.markedText == item.initialMark)
        #expect(doc.text == "前" + old + "後")
        #expect(!rig.log.contains(.commit))
        #expect(!rig.log.contains(.key))
        if item.setup.mode == target { #expect(rig.requests.isEmpty) }
        guard item.variants.contains(.nextCharacter) else { return }
        rig.clearLog()
        try rig.key(.character, scriptedReply(old + "a", mode: .halfASCII))
        #expect(rig.requests.first?.context.settings.mode == .halfASCII)
        #expect(doc.markedText == old + "a")
        #expect(doc.text == "前" + old + "a後")
    }

    private func check(_ outcome: MatrixCase.Outcome, in rig: CoreRig) {
        let (doc, result, mark, page) = (rig.document, outcome.result, outcome.mark, outcome.page)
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
}
