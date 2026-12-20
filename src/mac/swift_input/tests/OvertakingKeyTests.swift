// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
import TitiqReplyFixture
@testable import TitiqInput

// A key the application handles inside a question of ours, before the write
// it was asked for (#258). UnwrittenReplyTests has each kind of answer.
@MainActor
struct OvertakingKeyTests {
    private func typed(_ live: Bool) throws -> CoreRig {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        rig.clearLog()
        return rig
    }

    // Typing on: the session holds the reading of the mark shown, so nothing
    // is ended and no character is lost.
    @Test(arguments: [false, true])
    func typingOnContinuesTheConversion(live: Bool) throws {
        let rig = try typed(live)
        rig.beforeWrite = { try $0.press(.text("う"), character: "u") }
        try rig.press(.text("い"), character: "i")
        #expect(rig.document.text == "前かりいう後" && rig.document.markedText == "かりいう")
        #expect(rig.writes.count == 1 && !rig.log.contains(.reset))
    }

    // Protection changed, or the mark was clicked: the text shown ends.
    enum Change: CaseIterable { case protected, clicked }

    @Test(arguments: [false, true], Change.allCases)
    func typingOnAfterAChangeEndsTheText(live: Bool, change: Change) throws {
        let rig = try typed(live)
        if change == .clicked { try rig.notify(.click(rig.owner)) }
        rig.beforeWrite = { driver in
            if change == .protected {
                // Planned again under protection, and overtaken then.
                driver.document.secure = true
                driver.beforeWrite = { try $0.press(.text("う"), character: "u") }
            } else {
                try driver.press(.text("う"), character: "u")
            }
        }
        try rig.press(.text("い"), character: "i")
        #expect(rig.document.text == "前かりう後" && rig.document.markedText == "う", "\(rig.log)")
        #expect(rig.log.filter { $0 == .reset }.count == 1)
    }

    // Protection starts, or the application moves its text, unseen before the
    // key. The result is that of the same keys one after the other: ordinary
    // typing does not prove the mark again either.
    enum Unseen: CaseIterable { case protected, inserted }

    @Test(arguments: [false, true], Unseen.allCases)
    func anUnseenChangeIsAsInOrdinaryTyping(live: Bool, change: Unseen) throws {
        func happen(_ rig: CoreRig) throws {
            switch change {
            case .protected: rig.document.secure = true
            case .inserted:
                let document = rig.document
                let mark = try #require(document.mark), caret = document.selection
                try document.replace("新", at: 0..<0)
                document.mark = mark.lowerBound + 1..<mark.upperBound + 1
                document.selection = caret.lowerBound + 1..<caret.upperBound + 1
            }
        }
        var ends: [String] = []
        for nested in [false, true] {
            let rig = try typed(live)
            if nested {
                rig.beforeWrite = { driver in
                    try happen(driver)
                    try driver.press(.text("う"), character: "u")
                }
                try rig.press(.text("い"), character: "i")
            } else {
                try rig.press(.text("い"), character: "i")
                try happen(rig)
                try rig.press(.text("う"), character: "u")
            }
            let reads = rig.document.textReads
            try rig.press(.enter)
            #expect(rig.document.protectedReads == 0)
            if change == .protected { #expect(rig.document.textReads == reads) }
            ends.append(rig.document.text)
        }
        #expect(ends == Array(repeating: change == .protected ? "前かりいう後" : "新前かりいう後", count: 2), "\(ends)")
    }

    // A mark whose place is known, ended under protection: the report moves
    // between its check and the write.
    @Test(arguments: [false, true])
    func aReportThatMovesUnderProtectionKeepsTheText(live: Bool) throws {
        let rig = try typed(live)
        let document = rig.document
        document.secure = true
        var inner: Disposition?
        rig.beforeWrite = { driver in
            driver.beforeWrite = { _ in document.reportedMark = .reportedMark(location: 2, length: 2) }
            inner = try driver.key(.character, character: "u")
        }
        try rig.press(.enter)
        #expect(inner == .consumed && document.text == "前かり後" && document.mark == 1..<3)
        document.reportedMark = nil
        try rig.press(.text("え"), character: "e")
        #expect(document.text == "前かりえ後" && document.markedText == "え")
    }

    // A key that may write nothing would leave the reading behind the text.
    @Test(arguments: [false, true])
    func aKeyThatMayWriteNothingEndsTheText(live: Bool) throws {
        let rig = try typed(live)
        rig.beforeWrite = { try $0.press(.kana) }
        try rig.press(.text("い"), character: "i")
        #expect(rig.document.text == "前かり後" && rig.document.mark == nil && rig.session.reading.isEmpty)
    }

    // Deleting and Return act on the reading, shown or not.
    @Test(arguments: [false, true], [false, true])
    func editingKeysAnswerForTheWholeReading(live: Bool, deletes: Bool) throws {
        let rig = try typed(live)
        rig.beforeWrite = { try $0.press(deletes ? .delete : .enter) }
        try rig.press(.text("い"), character: "i")
        #expect(rig.document.text == (deletes ? "前かり後" : "前かりい後"))
        #expect(rig.document.markedText == (deletes ? "かり" : nil) && rig.writes.count == 1)
    }

    // Word and the like tell no selection, so the mark has no proven place.
    @Test(arguments: [false, true])
    func aFieldThatTellsNoSelectionKeepsTheText(live: Bool) throws {
        let document = FakeDocument("前後", selection: 1..<1)
        document.capabilities = EditProof.capabilities(bundle: "com.microsoft.Word", prefix: TitiqBundlePrefix())
            .union(.explicitReplacement)
        let rig = try CoreRig(document, live: live)
        try rig.press(.text("かり"))
        rig.beforeWrite = { try $0.press(.text("う"), character: "u") }
        try rig.press(.enter)
        #expect(document.text == "前かりう後" && document.markedText == "う", "\(rig.log)")
    }

    // The first character has no mark to prove its place. The caret may have
    // moved since: its reading is not carried to another place.
    @Test(arguments: [false, true], [false, true])
    func theFirstCharacterIsNotTypedElsewhere(live: Bool, moved: Bool) throws {
        let rig = try CoreRig(FakeDocument("前後", selection: 1..<1), live: live)
        rig.beforeWrite = { driver in
            if moved { driver.document.selection = 2..<2 }
            try driver.press(.text("い"), character: "i")
        }
        try rig.press(.text("か"), character: "k")
        #expect(rig.document.text == (moved ? "前後い" : "前い後") && rig.document.markedText == "い")
        #expect(rig.log.filter { $0 == .reset }.count == 1)
    }

    // Another key overtakes the write that ends the text: still once.
    @Test(arguments: [false, true])
    func aThirdKeyStillEndsTheTextOnce(live: Bool) throws {
        let rig = try typed(live)
        rig.beforeWrite = { driver in
            driver.beforeWrite = { try $0.press(.text("え"), character: "e") }
            try driver.press(.text("う"), character: "u")
        }
        try rig.press(.enter)
        #expect(rig.document.text == "前かりえ後" && rig.document.markedText == "え")
        #expect(rig.writes.count == 2)
    }

    // The place or the protection changes just before the write that ends the
    // text. The key is kept from the application, which would put it over the
    // mark, and the next one ends the text.
    @Test(arguments: [false, true], [false, true])
    func aChangeBeforeTheEndKeepsTheText(live: Bool, protects: Bool) throws {
        let rig = try typed(live)
        var inner: Disposition?
        rig.beforeWrite = { driver in
            driver.beforeWrite = {
                if protects { $0.document.secure = true } else { $0.document.selection = 1..<1 }
            }
            inner = try driver.key(.character, character: "u")
        }
        try rig.press(.enter)
        #expect(inner == .consumed && rig.document.text == "前かり後" && rig.document.mark == 1..<3)
        rig.document.secure = false
        rig.document.selection = 3..<3
        try rig.press(.text("え"), character: "e")
        #expect(rig.document.text == "前かりえ後" && rig.document.markedText == "え")
    }
}
