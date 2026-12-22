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

extension DeferredEisuTests {
    enum MoreModeKeys: CaseIterable { case eisuKana, threeEisu }

    private func moreModeKeys(_ sequence: MoreModeKeys, nested: Bool, raw: Reply? = nil) -> CoreRig.Hook {
        { driver in
            let first = try driver.key(.eisu)
            #expect(first == .consumed)
            if sequence == .threeEisu {
                let second = try driver.key(.eisu, nested ? nil : raw)
                #expect(second == .consumed)
                if !nested {
                    #expect(driver.document.text == "前karii後" && driver.core.mode == .direct)
                }
            }
            let last = try driver.key(sequence == .threeEisu ? .eisu : .kana)
            #expect(last == .consumed)
        }
    }

    @Test(arguments: [false, true], MoreModeKeys.allCases)
    func mixedAndThirdKeysPreserveTheWholeWord(live: Bool, sequence: MoreModeKeys) throws {
        for secure in [false, true] {
            for nested in [false, true] {
                let rig = try CoreRig(live: live)
                rig.document.secure = secure
                try rig.press(.text("かり"))
                rig.clearLog()
                let raw = scriptedReply(commit: "karii", mode: .halfASCII, live: live)
                let presses = moreModeKeys(sequence, nested: nested, raw: raw)
                if nested { rig.beforeWrite = presses }
                let reply = nested && sequence == .threeEisu ? raw : nil
                let outer = try rig.drive(.key(rig.owner, .character), reply: reply, then: nil,
                                          input: .text("い"), literal: "i")
                if !nested { try presses(rig) }
                #expect(outer == .consumed && !rig.log.contains(.delegate) && !rig.log.contains(.reset))
                #expect(rig.log.filter { $0 == .key }.count == 1)
                if secure { #expect(rig.requests.allSatisfy { $0.context.text == .protected }) }
                try checkModeSequence(rig, sequence)
                #expect(rig.document.protectedReads == 0)
            }
        }
    }

    private func checkModeSequence(_ rig: CoreRig, _ sequence: MoreModeKeys) throws {
        let actions = rig.log.filter {
            if case .mode = $0 { return true }
            return $0 == .commitRaw || $0 == .commit || $0 == .toggle
        }
        switch sequence {
        case .eisuKana:
            #expect(actions == [.mode(.halfASCII), .mode(.hiragana)])
            #expect(rig.core.mode == .hiragana && rig.session.commits == 0)
            #expect(rig.document.text == "前かりい後" && rig.document.markedText == "かりい")
            try rig.press(.text("う"), character: "u")
            #expect(rig.document.text == "前かりいう後" && rig.document.markedText == "かりいう")
        case .threeEisu:
            #expect(actions == [.mode(.halfASCII), .commitRaw, .commit, .mode(.direct)])
            #expect(rig.core.mode == .direct && rig.session.commits == 1)
            #expect(rig.document.text == "前karii後" && rig.document.mark == nil)
            rig.clearLog()
            let next = try rig.key(.character, character: "a")
            #expect(next == .passThrough && rig.document.text == "前kariia後" && rig.requests.isEmpty)
        }
    }

    @Test(arguments: [false, true], MoreModeKeys.allCases)
    func protectionStopsTheRemainingModeKeys(live: Bool, sequence: MoreModeKeys) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        rig.clearLog()
        rig.beforeWrite = moreModeKeys(sequence, nested: true)
        rig.afterWrite = { driver in
            try #require(driver.document.markedText == "かりい")
            driver.beforeSend = { $0.beforeSend = { $0.document.secure = true } }
        }
        let outer = try rig.press(.text("い"), character: "i")
        try #require(rig.document.secure)
        #expect(outer == .consumed && !rig.log.contains(.delegate))
        #expect(rig.log.filter { $0 == .mode(.halfASCII) }.count == 1 && rig.core.mode == .halfASCII)
        #expect(!rig.log.contains(.mode(.hiragana)) && !rig.log.contains(.commitRaw))
        #expect(rig.document.text == "前かりい後" && rig.document.protectedReads == 0)
    }
}

extension DeferredEisuTests {
    enum SecondEisu: CaseIterable { case beforeSend, duringSend }

    @Test(arguments: [false, true], SecondEisu.allCases)
    func secondEisuWaitsForTheModeSwitch(live: Bool, moment: SecondEisu) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        rig.clearLog()
        interruptWithEisu(rig, twice: false)
        var second: Disposition?
        rig.afterWrite = { driver in
            try #require(driver.document.markedText == "かりい")
            let press: CoreRig.Hook = { switching in
                #expect(switching.log.contains(.mode(.halfASCII)) == (moment == .duringSend))
                second = try switching.key(.eisu)
                #expect(!switching.log.contains(.commitRaw) && switching.document.markedText == "かりい")
            }
            switch moment {
            case .beforeSend: driver.beforeSend = press
            case .duringSend: driver.duringSend = press
            }
        }
        let raw = scriptedReply(commit: "karii", mode: .halfASCII, live: live)
        let outer = try rig.drive(.key(rig.owner, .character), reply: raw, then: nil,
                                  input: .text("い"), literal: "i")
        try #require(outer == .consumed && second == .consumed)
        #expect(rig.core.mode == .direct && rig.document.text == "前karii後" && rig.document.mark == nil)
        let third = try rig.key(.eisu)
        #expect(third == .consumed && rig.core.mode == .direct)
        let actions = rig.log.filter {
            if case .mode = $0 { return true }
            return $0 == .commitRaw || $0 == .commit
        }
        #expect(actions == [.mode(.halfASCII), .commitRaw, .commit, .mode(.direct)])
        #expect(rig.session.commits == 1 && !rig.log.contains(.reset) && !rig.log.contains(.delegate))
        #expect(rig.document.text == "前karii後" && rig.document.mark == nil)
        rig.clearLog()
        let next = try rig.key(.character, character: "a")
        #expect(next == .passThrough && rig.requests.isEmpty && rig.document.text == "前kariia後")
    }
}

// The converter has committed the original keys but the field still shows
// the Japanese mark. A third Eisu cannot replace or restart that commit.
extension DeferredEisuTests {
    enum ThirdEisu: CaseIterable { case afterCommit, beforeCommit, beforeDeferredCommit }

    private func commitWithThirdEisu(_ rig: CoreRig, live: Bool, timing: ThirdEisu) throws {
        try rig.press(.text("かり"))
        rig.clearLog()
        var third: Disposition?
        let interrupt: CoreRig.Hook = { driver in
            try #require(driver.log.contains(.commitRaw) && driver.session.commits == 1)
            try #require(driver.document.markedText == "かりい" && !driver.log.contains(.commit))
            third = try driver.key(.eisu)
        }
        let raw = scriptedReply(commit: "karii", mode: .halfASCII, live: live)
        if timing == .beforeDeferredCommit {
            interruptWithEisu(rig, twice: true)
            rig.afterWrite = { driver in
                // The first request changes mode, the second commits raw text.
                driver.duringSend = { $0.duringSend = { $0.beforeWrite = interrupt } }
            }
            let answer = try rig.drive(.key(rig.owner, .character), reply: raw, then: nil,
                                       input: .text("い"), literal: "i")
            #expect(answer == .consumed)
        } else {
            try rig.press(.text("い"), character: "i")
            let first = try rig.key(.eisu)
            if timing == .beforeCommit { rig.beforeWrite = interrupt }
            let second = try rig.key(.eisu, raw)
            #expect(first == .consumed && second == .consumed)
            if timing == .afterCommit { third = try rig.key(.eisu) }
        }
        #expect(third == .consumed && !rig.log.contains(.delegate))
    }

    @Test(arguments: [false, true], ThirdEisu.allCases)
    func thirdEisuKeepsTheRawCommitOnce(live: Bool, timing: ThirdEisu) throws {
        for secure in [false, true] {
            let rig = try CoreRig(live: live)
            rig.document.secure = secure
            try commitWithThirdEisu(rig, live: live, timing: timing)
            #expect(!rig.log.contains(.reset) && rig.log.filter { $0 == .key }.count == 1)
            if secure { #expect(rig.requests.allSatisfy { $0.context.text == .protected }) }
            try checkModeSequence(rig, .threeEisu)
            #expect(rig.document.protectedReads == 0)
        }
    }

    // Even a successful raw reply belongs to the original field only.
    @Test(arguments: [false, true])
    func thirdEisuCannotCarryTheRawCommitIntoAnotherField(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かりい"))
        try rig.key(.eisu)
        let other = FakeDocument("左右", selection: 1..<1)
        rig.clearLog()
        rig.beforeWrite = { driver in
            try #require(driver.log.contains(.commitRaw))
            let third = try driver.key(.eisu)
            try #require(third == .consumed)
            try driver.activate(other)
        }
        try rig.key(.eisu, scriptedReply(commit: "karii", mode: .halfASCII, live: live))
        #expect(rig.document === other && other.text == "左右" && other.mark == nil)
        #expect(rig.log.filter { $0 == .commitRaw }.count == 1 && !rig.log.contains(.delegate))
    }
}
