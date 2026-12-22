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

    @Test(arguments: [false, true], [false, true])
    func aThirdKeyStillEndsTheTextOnce(live: Bool, nested: Bool) throws {
        let rig = try typed(live)
        var second: Disposition?, third: Disposition?
        let typeE: CoreRig.Hook = { third = try $0.press(.text("え"), character: "e") }
        let typeU: CoreRig.Hook = { driver in
            if nested { driver.beforeWrite = typeE }
            second = try driver.press(.text("う"), character: "u")
            if !nested { try typeE(driver) }
        }
        if nested { rig.beforeWrite = typeU }
        let first = try rig.press(.enter)
        if !nested { try typeU(rig) }
        #expect(first == .consumed && second == .consumed && third == .consumed)
        #expect(rig.document.text == "前かりうえ後" && rig.document.markedText == "うえ")
        #expect(rig.log.filter { $0 == .commit }.count == 1 && !rig.log.contains(.delegate))
        try rig.press(.text("お"), character: "o")
        try rig.press(.enter)
        #expect(rig.document.text == "前かりうえお後" && rig.document.mark == nil)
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

// Before the first mark appears, the next character can continue the
// reading only at the original insertion point (#408).
@MainActor
struct InitialCharacterTests {
    @Test(arguments: [false, true], [false, true])
    func onlyTheOriginalCaretKeepsBothCharacters(live: Bool, moved: Bool) throws {
        let rig = try CoreRig(FakeDocument("前後", selection: 1..<1), live: live)
        rig.clearLog()
        var inner: Disposition?
        rig.beforeWrite = { driver in
            if moved { driver.document.selection = 2..<2 }
            inner = try driver.press(.text("い"), character: "i")
        }
        let outer = try rig.press(.text("か"), character: "k")
        let text = moved ? "前後い" : "前かい後"
        #expect(outer == .consumed && inner == .consumed)
        #expect(rig.document.text == text && rig.document.markedText == (moved ? "い" : "かい"))
        #expect(rig.writes.count == 1 && rig.log.filter { $0 == .reset }.count == (moved ? 1 : 0))
        try rig.press(.enter)
        #expect(rig.document.text == text && rig.document.mark == nil && rig.session.commits == 1)
    }

    enum Change: CaseIterable {
        case unknownStart, unknownNow, protected
        case movedBeforeSend, movedDuringSend, movedBeforeWrite, protectedBeforeWrite
    }

    // The second key may already have reached the converter when the place
    // changes. Check the next key too, so delayed stale text cannot escape.
    @Test(arguments: [false, true], Change.allCases)
    func anUnprovenCaretNeverInheritsTheFirstCharacter(live: Bool, change: Change) throws {
        let document = FakeDocument()
        if change == .unknownStart { document.reportedSelection = .unavailable }
        let rig = try CoreRig(document, live: live)
        var changed = false
        rig.beforeWrite = { driver in
            let invalidate: CoreRig.Hook = { _ in
                changed = true
                switch change {
                case .unknownStart: document.reportedSelection = nil
                case .unknownNow: document.reportedSelection = .unavailable
                case .protected, .protectedBeforeWrite: document.secure = true
                case .movedBeforeSend, .movedDuringSend, .movedBeforeWrite: document.selection = 2..<2
                }
            }
            switch change {
            case .movedBeforeSend: driver.beforeSend = invalidate
            case .movedDuringSend: driver.duringSend = invalidate
            case .movedBeforeWrite, .protectedBeforeWrite: driver.beforeWrite = invalidate
            default: try invalidate(driver)
            }
            try driver.press(.text("い"), character: "i")
        }
        try rig.press(.text("か"), character: "k")
        #expect(changed && document.protectedReads == 0)
        let moved = [.movedBeforeSend, .movedDuringSend, .movedBeforeWrite].contains(change)
        let typed = document.text != "前後"
        #expect(!typed || document.text == (moved ? "前後い" : "前い後"))
        #expect(document.markedText == (typed ? "い" : nil))
        document.reportedSelection = nil
        document.secure = false
        try rig.press(.text("う"), character: "u")
        try rig.press(.enter)
        let word = typed ? "いう" : "う"
        #expect(document.text == (moved ? "前後\(word)" : "前\(word)後") && document.mark == nil)
    }

    // A third key interrupts the second key's observation. The new field
    // reports the same insertion point as the old one.
    @Test(arguments: [false, true], [false, true])
    func aThirdKeyStartsAtItsOwnCaret(live: Bool, switchesField: Bool) throws {
        let original = FakeDocument()
        let other = FakeDocument("左右", selection: 1..<1)
        let rig = try CoreRig(original, live: live)
        var third: Disposition?
        rig.beforeWrite = { driver in
            driver.duringObservation = { inner in
                if switchesField {
                    try inner.activate(other)
                } else {
                    original.selection = 2..<2
                }
                third = try inner.press(.text("う"), character: "u")
            }
            try driver.press(.text("い"), character: "i")
        }
        try rig.press(.text("か"), character: "k")
        try #require(third == .consumed)
        let target = switchesField ? other : original
        let text = switchesField ? "左う右" : "前後う"
        #expect(target.text == text && target.markedText == "う" && rig.writes.count == 1)
        try rig.press(.enter)
        #expect(target.text == text && target.mark == nil)
        if switchesField {
            #expect(original.text == "前後" && original.mark == nil)
            try rig.activate(original)
            try rig.press(.text("え"), character: "e")
            try rig.press(.enter)
            #expect(original.text == "前え後" && original.mark == nil && other.text == text)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func anUnusedSecondKeyLeavesNoHiddenReading(live: Bool, moved: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.clearLog()
        var inner: Disposition?
        rig.beforeWrite = { driver in
            if moved {
                driver.duringSend = { $0.beforeSend = { $0.document.selection = 2..<2 } }
            }
            inner = try driver.key(.character, scriptedReply(consumed: false), character: "i")
        }
        try rig.press(.text("か"), character: "k")
        let answer = try #require(inner)
        #expect(answer == (moved ? .consumed : .passThrough))
        #expect(rig.document.text == (moved ? "前後" : "前i後") && rig.document.mark == nil)
        #expect(rig.document.selection == 2..<2)
        #expect(rig.log.contains(.reset) && rig.session.reading.isEmpty)
        try rig.press(.text("う"), character: "u")
        try rig.press(.enter)
        #expect(rig.document.text == (moved ? "前後う" : "前iう後") && rig.document.mark == nil)
    }
}

extension InitialCharacterTests {
    enum Reactivation: CaseIterable { case firstSend, beforeSecondSend, beforeSecondWrite }

    @Test(arguments: [false, true], Reactivation.allCases)
    func theReadingCannotCrossAReactivation(live: Bool, moment: Reactivation) throws {
        let rig = try CoreRig(live: live)
        var advanced = false
        let reactivate: CoreRig.Hook = { driver in
            let owner = driver.owner
            let revision = driver.core.revision
            try driver.notify(.activate(owner, live: driver.liveFields))
            advanced = driver.core.owner == owner && driver.core.revision != revision
        }
        if moment == .firstSend { rig.duringSend = reactivate }
        var second = false
        rig.beforeWrite = { driver in
            second = true
            switch moment {
            case .firstSend: break
            case .beforeSecondSend: driver.beforeSend = reactivate
            case .beforeSecondWrite: driver.beforeWrite = reactivate
            }
            try driver.press(.text("い"), character: "i")
        }
        try rig.press(.text("か"), character: "k")
        try #require(advanced && second)
        try checkFreshTyping(rig)
    }

    // Only the probe just after the length or context read sees protection.
    @Test(arguments: [false, true], [false, true])
    func transientProtectionStopsContinuation(live: Bool, afterLength: Bool) throws {
        let rig = try CoreRig(live: live)
        var protectedOnce = false
        rig.beforeWrite = { driver in
            let arm = { [unowned driver] in
                driver.document.onTextRead = nil
                driver.protectionProbe = { [unowned driver] in
                    driver.protectionProbe = nil
                    protectedOnce = true
                    return true
                }
            }
            if afterLength {
                driver.duringObservation = { _ in arm() }
            } else {
                driver.beforeSend = { $0.document.onTextRead = arm }
            }
            try driver.press(.text("い"), character: "i")
        }
        try rig.press(.text("か"), character: "k")
        try #require(protectedOnce)
        if afterLength { #expect(rig.document.text == "前い後" && rig.document.markedText == "い") }
        #expect(rig.document.protectedReads == 0)
        try checkFreshTyping(rig)
    }

    private func checkFreshTyping(_ rig: CoreRig) throws {
        let typed = rig.document.text != "前後"
        #expect(!typed || rig.document.text == "前い後")
        #expect(rig.document.markedText == (typed ? "い" : nil))
        try rig.press(.text("う"), character: "u")
        try rig.press(.enter)
        #expect(rig.document.text == (typed ? "前いう後" : "前う後") && rig.document.mark == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func aThirdKeyBeforeResetCannotInheritAnUnusedReading(live: Bool, reactivated: Bool) throws {
        let rig = try CoreRig(live: live)
        var third: Disposition?
        let interrupt: CoreRig.Hook = { resetting in
            resetting.document.selection = 2..<2
            third = try resetting.press(.text("う"), character: "u")
        }
        if reactivated {
            rig.duringSend = { driver in
                let revision = driver.core.revision
                try driver.notify(.activate(driver.owner, live: driver.liveFields))
                #expect(driver.core.revision != revision)
            }
        }
        rig.beforeWrite = { driver in
            if reactivated {
                driver.beforeSend = interrupt
                try driver.press(.text("い"), character: "i")
            } else {
                driver.duringSend = { $0.beforeSend = interrupt }
                try driver.key(.character, scriptedReply(consumed: false), character: "i")
            }
        }
        try rig.press(.text("か"), character: "k")
        try #require(third == .consumed)
        #expect(rig.document.text == "前後う" && rig.document.markedText == "う")
        try rig.press(.enter)
        #expect(rig.document.text == "前後う" && rig.document.mark == nil)
    }
}
