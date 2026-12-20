// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// IDs are fixture preconditions, never a second state machine in the IME.
struct MatrixCase: Decodable, Sendable, CustomStringConvertible {
    enum Row: String, Decodable, Sendable, CaseIterable {
        // The raw values are the row IDs of the table (titiq_swift_input.md).
        case direct = "DIRECT", rowA = "A", rowB = "B", rowC = "C", rowD = "D", rowE = "E", rowF = "F"
        case rowR = "R", rowRReady = "R_READY", rowRC = "RC"
    }

    enum Action: String, Decodable, Sendable, CaseIterable {
        case delegate = "アプリ", start = "開始", append = "追加", resume = "継続"
        case commitThenStart = "確定後開始", insertSpace = "空白"
        case convert = "変換", convertAndList = "変換一覧", list = "一覧"
        case nextCandidate = "次候補", nextPrediction = "次予測", reconvert = "再変換"
        case commitAll = "全体確定", backspace = "一字削除"
        case deleteReading = "読み削除", deleteInput = "入力削除"
        case cancel = "取消", reading = "読みへ", typedInput = "入力へ", original = "原文へ"
        case direct = "直入力", halfASCII = "半角英数", hiragana = "ひらがな"
    }

    // A key of the setup, and the list it must leave open.
    enum Operation: String, Decodable, Sendable { case space, tab, reconvert, escape }
    enum Candidate: String, Decodable, Sendable { case conversion, prediction }

    struct Setup: Decodable, Sendable {
        let document: String
        let selectionStart: Int
        let selectionLength: Int
        let mode: InputMode
        let liveMinimum: Int
        let correction: Bool
        let startMilliseconds: UInt64
        let roman: String
        let steps: [Operation]
        let requiredCandidate: Candidate?
    }

    enum Variant: String, Decodable, Sendable {
        case initialListSetting, firstChoiceAndSecondChoiceWithI, nextCharacter
    }
    enum Evidence: String, Decodable, Sendable {
        case specified, compareWithBaseline
    }

    let id: Row
    let live: Bool
    let key: KeyKind
    let expectedAction: Action
    let setup: Setup
    let variants: [Variant]
    let evidenceStatus: Evidence

    var description: String { "\(id.rawValue)/\(live ? "on" : "off")/\(key.rawValue)" }

    static func load() throws -> [Self] {
        try JSONDecoder().decode([Self].self, from: Data(normalKeyMatrixJSON.utf8))
    }
}

// These tests validate inputs to the eventual replay. They make no claims
// about Session output, learning or what an application has written.
struct MatrixFixtureTests {
    @Test func allNormalInputsArePresent() throws {
        let cases = try MatrixCase.load()
        #expect(cases.count == 119)
        #expect(Set(cases.map(\.description)).count == 119)
        let keys: Set<KeyKind> = [.character, .space, .return, .delete, .escape, .eisu, .kana]
        for row in MatrixCase.Row.allCases {
            for live in [false, true] {
                let inputs = cases.filter { $0.id == row && $0.live == live }
                let excluded = live ? row == .rowB : (row == .rowC || row == .rowD)
                #expect(Set(inputs.map(\.key)) == (excluded ? [] : keys), "\(row) live=\(live)")
            }
        }
    }

    @Test(arguments: try MatrixCase.load())
    func normalInputFixture(_ item: MatrixCase) throws {
        let setup = item.setup
        let selection = try #require(DocumentRange(location: setup.selectionStart,
                                                   length: setup.selectionLength))
        let range = NSRange(location: selection.location, length: selection.length)
        let selected = try #require(Range(range, in: setup.document))
        let reediting = [.rowR, .rowRReady, .rowRC].contains(item.id)
        #expect(String(setup.document[selected]) == (reediting ? "nihon" : ""))
        #expect(setup.document[..<selected.lowerBound] == "前")
        #expect(setup.document[selected.upperBound...] == "後")
        #expect(setup.mode == (item.id == .direct ? InputMode.direct : .hiragana))
        #expect(!setup.correction)
        #expect(setup.liveMinimum == 2)
        #expect(setup.startMilliseconds == 0)

        // A suggestion window alone does not satisfy F. R_READY requires
        // leaving the selected reconversion, unlike R and RC.
        switch item.id {
        case .direct, .rowA, .rowB, .rowC, .rowD:
            #expect(setup.steps.isEmpty)
        case .rowE:
            #expect(setup.steps == [.space, .space])
        case .rowF:
            #expect(setup.steps == [.tab])
        case .rowR:
            #expect(setup.steps == [.reconvert])
        case .rowRReady:
            #expect(setup.steps == [.reconvert, .space, .escape])
        case .rowRC:
            #expect(setup.steps == [.reconvert, .space])
        }
        #expect(setup.roman.isEmpty == (reediting || item.id == .direct || item.id == .rowA))
        #expect((setup.requiredCandidate == .prediction) == (item.id == .rowF))
        #expect((setup.requiredCandidate == .conversion) == (item.id == .rowE || item.id == .rowRC))

        let firstList = item.key == .space && (item.id == .rowB || item.id == .rowRReady)
        let typingAfterConversion = item.key == .character && item.id == .rowE
        #expect(item.variants.contains(.initialListSetting) == firstList)
        #expect(item.variants.contains(.firstChoiceAndSecondChoiceWithI) == typingAfterConversion)

        // Pending comparisons must remain visible, even if a fixture is valid.
        let nextCharacter = item.key == .eisu && item.id != .direct && item.id != .rowA
        let afterChoice = item.key == .character && (item.id == .rowF || item.id == .rowRC)
        #expect(item.variants.contains(.nextCharacter) == nextCharacter)
        #expect((item.expectedAction == .halfASCII) == nextCharacter)
        #expect((item.evidenceStatus == .compareWithBaseline) == (nextCharacter || afterChoice))
    }
}
