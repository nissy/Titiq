// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// Eisu changes the input mode while the mark is present. Only the second
// press commits the original keystrokes (#408).
@MainActor
struct DeferredEisuTests {
    enum EisuTiming: CaseIterable { case ordinary, firstBeforeWrite, bothBeforeWrite }

    private func interruptWithEisu(_ rig: CoreRig, twice: Bool, interval: UInt64? = nil) {
        rig.beforeWrite = { driver in
            try #require(driver.document.markedText == "かり" && driver.session.reading == "かりい")
            let start = driver.clock
            let first = try driver.key(.eisu)
            #expect(first == .consumed)
            if twice {
                if let interval { driver.clock = start + interval }
                let second = try driver.key(.eisu)
                #expect(second == .consumed)
            }
        }
    }

    private func appendBeforeEisu(live: Bool, timing: EisuTiming, raw: Reply? = nil) throws -> CoreRig {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        rig.clearLog()
        let both = timing == .bothBeforeWrite
        if timing != .ordinary {
            interruptWithEisu(rig, twice: both)
            rig.afterWrite = { driver in
                #expect(driver.document.markedText == "かりい" && !driver.log.contains(.mode(.halfASCII)))
            }
        }
        // FakeSession appends the character. ConverterScript answers the mode
        // request from the reading it still has. Only COMMIT_RAW_TEXT needs a reply.
        let outer = try rig.drive(.key(rig.owner, .character), reply: both ? raw : nil, then: nil,
                                  input: .text("い"), literal: "i")
        #expect(outer == .consumed)
        if timing == .ordinary {
            let first = try rig.key(.eisu)
            #expect(first == .consumed)
        }
        if !both {
            #expect(rig.core.mode == .halfASCII && rig.session.reading == "かりい")
            #expect(rig.document.text == "前かりい後" && rig.document.markedText == "かりい")
            #expect(!rig.log.contains(.commitRaw) && !rig.log.contains(.commit))
            if let raw {
                let second = try rig.key(.eisu, raw)
                #expect(second == .consumed)
            }
        }
        #expect(!rig.log.contains(.delegate) && !rig.log.contains(.reset))
        #expect(rig.log.filter { $0 == .key }.count == 1)
        return rig
    }

    @Test(arguments: [false, true], [EisuTiming.ordinary, .firstBeforeWrite])
    func singleEisuKeepsTheReadingForASCIIInput(live: Bool, timing: EisuTiming) throws {
        let rig = try appendBeforeEisu(live: live, timing: timing)
        #expect(rig.log.filter { $0 == .mode(.halfASCII) }.count == 1)
        try rig.press(.text("a"), character: "a")
        #expect(rig.document.markedText == "かりいa")
        try rig.press(.enter)
        #expect(rig.document.text == "前かりいa後" && rig.document.mark == nil && rig.session.commits == 1)
        #expect(rig.core.mode == .direct && !rig.log.contains(.commitRaw))
    }

    @Test(arguments: [false, true], EisuTiming.allCases)
    func doubleEisuCommitsAllOriginalKeysOnce(live: Bool, timing: EisuTiming) throws {
        let raw = scriptedReply(commit: "karii", mode: .halfASCII, live: live)
        let rig = try appendBeforeEisu(live: live, timing: timing, raw: raw)
        let actions = rig.log.filter { $0 == .mode(.halfASCII) || $0 == .commitRaw || $0 == .commit }
        #expect(actions == [.mode(.halfASCII), .commitRaw, .commit])
        #expect(rig.document.text == "前karii後" && rig.document.mark == nil && rig.session.commits == 1)
        #expect(rig.core.mode == .direct && rig.session.reading.isEmpty)
        let next = try rig.key(.character, character: "a")
        #expect(next == .passThrough && rig.document.text == "前kariia後")
    }

    @Test(arguments: [false, true])
    func failedModeSendStopsTheDeferredEisuPair(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        rig.clearLog()
        rig.converter.nextModeReply = scriptedReply(mode: nil, consumed: nil, sent: false, error: .failure)
        interruptWithEisu(rig, twice: true)
        let answer = try rig.press(.text("い"), character: "i")
        #expect(rig.log.filter { $0 == .mode(.halfASCII) }.count == 1)
        #expect(answer == .consumed && !rig.log.contains(.delegate) && !rig.log.contains(.commitRaw))
        #expect(rig.document.text == "前かりい後" && rig.log.filter { $0 == .key }.count == 1)
    }

    @Test(arguments: [false, true])
    func deferredEisuPressesHalfASecondApartDoNotCommitRawText(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        rig.clearLog()
        interruptWithEisu(rig, twice: true, interval: 500_000_000)
        let answer = try rig.press(.text("い"), character: "i")
        #expect(answer == .consumed && !rig.log.contains(.delegate) && !rig.log.contains(.commitRaw))
        #expect(rig.core.mode == .halfASCII && rig.session.commits == 0)
        #expect(rig.document.text == "前かりい後" && rig.document.markedText == "かりい")
    }

    enum EisuProtection: CaseIterable { case observingSingle, observingPair, beforeMode, beforeRaw }

    @Test(arguments: [false, true], EisuProtection.allCases)
    func protectionBeforeDeferredEisuKeepsTheAppendedCharacter(live: Bool, moment: EisuProtection) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        rig.clearLog()
        interruptWithEisu(rig, twice: moment != .observingSingle)
        rig.afterWrite = { driver in
            try #require(driver.document.markedText == "かりい")
            let protect: CoreRig.Hook = { $0.document.secure = true }
            switch moment {
            case .observingSingle, .observingPair: driver.duringObservation = protect
            case .beforeMode: driver.beforeSend = protect
            case .beforeRaw: driver.beforeSend = { $0.beforeSend = protect }
            }
        }
        let answer = try rig.press(.text("い"), character: "i")
        try #require(rig.document.secure)
        #expect(answer == .consumed && !rig.log.contains(.delegate))
        #expect(rig.log.filter { $0 == .mode(.halfASCII) }.count == (moment == .beforeRaw ? 1 : 0))
        #expect(rig.core.mode == (moment == .beforeRaw ? .halfASCII : .hiragana))
        #expect(!rig.log.contains(.commitRaw) && rig.log.filter { $0 == .key }.count == 1)
        #expect(rig.document.text == "前かりい後" && rig.document.protectedReads == 0)
    }

    @Test(arguments: [false, true], [false, true])
    func interruptedSecondEisuCannotPairWithTheThird(live: Bool, stillProtected: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        rig.clearLog()
        interruptWithEisu(rig, twice: true)
        rig.afterWrite = { driver in
            try #require(driver.document.markedText == "かりい")
            driver.duringSend = { switching in
                try #require(switching.log.last == .mode(.halfASCII))
                switching.duringObservation = { observing in
                    try #require(observing.core.mode == .halfASCII)
                    observing.document.secure = true
                }
            }
        }
        let outer = try rig.press(.text("い"), character: "i")
        try #require(outer == .consumed && rig.document.secure && !rig.log.contains(.commitRaw))
        try #require(rig.document.text == "前かりい後" && rig.core.mode == .halfASCII)
        #expect(!rig.log.contains(.delegate) && rig.log.filter { $0 == .key }.count == 1)
        rig.document.secure = stillProtected
        rig.clearLog()
        // No raw reply is provided. A stale pair must fail even if the
        // converter would have rejected COMMIT_RAW_TEXT.
        defer {
            #expect(!rig.log.contains(.commitRaw) && !rig.log.contains(.delegate))
            #expect(rig.document.text == "前かりい後" && rig.document.protectedReads == 0)
        }
        let third = try rig.key(.eisu)
        #expect(third == .consumed)
    }
}
