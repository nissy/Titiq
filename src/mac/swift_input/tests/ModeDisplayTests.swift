// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
import TitiqReplyFixture
@testable import TitiqInput

// The input menu shows the mode Titiq is in. What cut the change of mode short
// leaves the display to the next operation that can ask for it, once (#403).
@MainActor
struct ModeDisplayTests {
    enum Interruption: CaseIterable { case click, sameField, otherField }
    enum Point: CaseIterable { case beforeWrite, afterWrite }
    enum Change: CaseIterable { case asked, answered }

    // To direct input, asked for or by a converter's answer, cut short at
    // the write that ends the mark.
    private func cutShort(_ rig: CoreRig, _ change: Change, _ point: Point, _ interruption: Interruption) throws {
        try rig.press(.text("かり"))
        rig.clearLog()
        let event: CoreRig.Hook = {
            try $0.notify(interruption == .click ? .click($0.owner) : .deactivate($0.owner))
        }
        switch point {
        case .beforeWrite: rig.beforeWrite = event
        case .afterWrite: rig.afterWrite = event
        }
        switch change {
        case .asked:
            rig.converter.nextModeReply = scriptedReply(commit: "かり", mode: .direct)
            try rig.notify(.mode(rig.owner, .direct))
        case .answered: try rig.key(.other, scriptedReply(commit: "かり", mode: .direct))
        }
        try #require(rig.core.mode == .direct)
        // A click resets the session: an operation, which shows the mode as
        // it ends. A departure ends with no active field to ask.
        let now: [InputMode] = interruption == .click ? [.direct] : []
        #expect(rig.display.modes == now, "\(interruption) \(point)")
    }

    @Test(arguments: [false, true], Change.allCases)
    func aModeCutShortIsShownOnceByTheNextOperation(live: Bool, change: Change) throws {
        for interruption in Interruption.allCases {
            for point in Point.allCases {
                let rig = try CoreRig(live: live)
                try cutShort(rig, change, point, interruption)
                switch interruption {
                case .click: break
                case .sameField: try rig.activate(rig.document)
                case .otherField: try rig.activate(FakeDocument("別欄"))
                }
                #expect(rig.display.modes == [.direct], "\(interruption) \(point)")
                let answer = try rig.key(.character)
                #expect(answer == .passThrough, "\(interruption) \(point)")
                #expect(rig.display.modes == [.direct], "\(interruption) \(point)")
                try rig.key(.character)
                #expect(rig.display.modes == [.direct], "\(interruption) \(point)")
            }
        }
    }

    // macOS names direct input and half-width Latin alike: the mode just
    // shown comes back as half-width Latin, here while the mark is still to
    // be proven again. It asks for nothing new.
    @Test(arguments: [false, true], Change.allCases)
    func theModeShownComingBackChangesNothing(live: Bool, change: Change) throws {
        for interruption in Interruption.allCases {
            for point in Point.allCases {
                let rig = try CoreRig(live: live)
                try cutShort(rig, change, point, interruption)
                switch interruption {
                case .click: break
                case .sameField: try rig.activate(rig.document)
                case .otherField: try rig.activate(FakeDocument("別欄"))
                }
                let (text, writes, requests) = (rig.document.text, rig.writes.count, rig.requests.count)
                try rig.notify(.mode(rig.owner, .halfASCII))
                #expect(rig.core.mode == .direct, "\(interruption) \(point)")
                #expect(rig.document.text == text && rig.writes.count == writes, "\(interruption) \(point)")
                #expect(rig.requests.count == requests, "\(interruption) \(point)")
                #expect(rig.display.modes == [.direct], "\(interruption) \(point)")
            }
        }
    }

    // Cut short before the converter answers, the switch never happened, and
    // the menu, which already shows it, is told so once (#478).
    @Test(arguments: [false, true])
    func aSwitchCutShortBeforeTheAnswerIsShownBackOnce(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        rig.clearLog()
        rig.beforeSend = { try $0.notify(.click($0.owner)) }
        try rig.notify(.mode(rig.owner, .direct))
        #expect(rig.core.mode == .hiragana)
        try rig.press(.text("う"), character: "u")
        #expect(rig.core.mode == .hiragana && rig.display.modes == [.hiragana])
    }

    // A temporary mode cut short in a field left ends there: the menu never
    // showed it, and the mode restored is the one still shown.
    @Test(arguments: [false, true])
    func aTemporaryModeNeverShownIsNotShownLater(live: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.beforeWrite = { try $0.notify(.deactivate($0.owner)) }
        try rig.key(.shiftCharacter, scriptedReply("A", mode: .halfASCII, comeback: .hiragana))
        try #require(rig.core.mode == .halfASCII && rig.display.modes.isEmpty)
        try rig.activate(FakeDocument("別欄"))
        #expect(rig.core.mode == .hiragana && rig.display.modes.isEmpty)
    }

    @Test(arguments: [false, true])
    func kanaAfterASwitchCutShortShowsHiraganaLast(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try cutShort(rig, .asked, .beforeWrite, .sameField)
        try rig.activate(rig.document)
        try rig.key(.kana)
        #expect(rig.core.mode == .hiragana && rig.display.modes == [.direct, .hiragana])
    }

    // A field that cannot show the mode leaves it for one that can.
    @Test(arguments: [false, true])
    func aFieldThatCannotShowTheModeLeavesItForOneThatCan(live: Bool) throws {
        let word = FakeDocument("別欄")
        word.capabilities = EditProof.capabilities(bundle: "com.microsoft.Word", prefix: "test")
        let rig = try CoreRig(live: live)
        let first = rig.document
        try cutShort(rig, .asked, .beforeWrite, .otherField)
        try rig.activate(word)
        try rig.key(.character)
        #expect(rig.display.modes.isEmpty && !rig.log.contains(.displayMode))
        try rig.activate(first)
        #expect(rig.display.modes == [.direct])
    }

    // The host sends the mode back, or a click comes, before its call returns.
    @Test(arguments: [false, true], [false, true])
    func anEventInsideTheDisplayDoesNotRepeatIt(live: Bool, click: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.holding.duringModeDisplay = { rig in
            #expect(throws: Never.self) {
                try rig.notify(click ? .click(rig.owner) : .mode(rig.owner, .halfASCII))
            }
        }
        try rig.notify(.mode(rig.owner, .direct))
        #expect(rig.holding.duringModeDisplay == nil && rig.core.mode == .direct)
        try rig.key(.character)
        #expect(rig.display.modes == [.direct])
    }

    // A key inside the display changes the mode again: the older call's return
    // neither shows nor forgets the newer one.
    @Test(arguments: [false, true])
    func aKeyInsideTheDisplayShowsItsOwnMode(live: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.holding.duringModeDisplay = { rig in
            #expect(throws: Never.self) { try rig.key(.kana) }
        }
        try rig.notify(.mode(rig.owner, .direct))
        #expect(rig.core.mode == .hiragana && rig.display.modes == [.direct, .hiragana])
        try rig.press(.text("あ"))
        #expect(rig.display.modes == [.direct, .hiragana])
    }

    // The control: left alone, a change is shown at once and only then.
    @Test(arguments: [false, true])
    func aModeLeftAloneIsShownAtOnce(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        #expect(rig.display.modes.isEmpty)
        rig.converter.nextModeReply = scriptedReply(commit: "かり", mode: .direct)
        try rig.notify(.mode(rig.owner, .direct))
        #expect(rig.document.text == "前かり後" && rig.display.modes == [.direct])
        try rig.key(.character)
        #expect(rig.display.modes == [.direct])
    }

    @Test(arguments: [false, true])
    func aRefusedDisplayIsNotAskedAgain(live: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.display.refusesModes = true
        try rig.notify(.mode(rig.owner, .direct))
        try rig.key(.character)
        #expect(rig.core.mode == .direct && rig.display.modes == [.direct])
    }
}
