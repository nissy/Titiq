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
        case .DIRECT, .A: nil
        case .B, .C: "あ"
        case .D: "会議"
        case .E: "きょうは"
        case .F: "よろしくお願いします"
        case .R: "nihon"
        case .R_READY: "にほん"
        case .RC: "日本"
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
                if id == .E && firstChoice && index > 0 { continue }
                let values = id == .E ? ["今日は", "きょうは", "京は"] : ["日本", "二本"]
                let focus = id == .E ? index : 0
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
            let page = try #require(rig.page?.2)
            try #require(page.category == category)
            try #require(page.focusedIndex == (id == .E && !firstChoice ? 1 : 0))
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
            let response = item.id == .DIRECT ? nil : scriptedReply(consumed: false)
            let answer = try rig.key(item.key, response)
            #expect(answer == .passThrough)
            #expect(rig.requests.count == (item.id == .DIRECT ? 0 : 1))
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
            let values = item.id == .R || item.id == .R_READY ? ["日本", "二本"] : ["亜", "阿"]
            mark = values[0]
            if list || item.expectedAction != .convert {
                page = samplePage(.conversion, values, focus: 0)
            }
        case .list:
            mark = "会議"
            page = samplePage(.conversion, ["会議", "懐疑"], focus: 0)
        case .nextCandidate:
            let values = item.id == .RC ? ["日本", "二本"] : ["今日は", "きょうは", "京は"]
            mark = values.last
            page = samplePage(.conversion, values, focus: UInt32(values.count - 1))
        case .nextPrediction:
            mark = "宜しく"
            page = samplePage(.prediction, ["よろしくお願いします", "宜しく"], focus: 1)
        case .commitAll: result = old
        case .backspace: mark = old.count > 1 ? String(old.dropLast()) : nil
        case .deleteReading: mark = item.id == .D ? "かい" : (item.id == .RC ? "にほ" : "きょう")
        case .deleteInput: mark = "よろし"
        case .cancel: break
        case .reading: mark = item.id == .D ? "かいぎ" : (item.id == .RC ? "にほん" : "きょうは")
        case .typedInput: mark = "よろしく"
        case .original: result = "nihon"
        }
        let answer = try rig.key(item.key, scriptedReply(mark, commit: result, candidates: page),
                                 character: character)
        #expect(answer == .consumed)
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
        #expect(rig.page?.2.category == page?.category)
        #expect(rig.page?.2.focusedIndex == page?.focusedIndex)
        #expect(rig.page?.2.rows.map(\.value) == page?.rows.map(\.value))
    }
}
