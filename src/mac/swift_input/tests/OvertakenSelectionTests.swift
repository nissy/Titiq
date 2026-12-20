// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
import TitiqReplyFixture
@testable import TitiqInput

// A key that overtakes the conversion of a selection (#400), and a tool's
// text over a mark (#402): the session's reading must not follow the key to
// a place it was not read from.
@MainActor
struct OvertakenSelectionTests {
    enum Moment: CaseIterable { case sending, comparing, writing }
    enum Change: CaseIterable { case none, moved, retyped, protected }

    private func reconvert(_ rig: CoreRig, at moment: Moment, _ event: @escaping CoreRig.Hook) throws {
        switch moment {
        case .sending: rig.duringSend = event
        case .comparing: rig.beforeHostCall = event
        case .writing: rig.beforeWrite = event
        }
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("きょう"))
    }

    private func make(_ change: Change, _ document: FakeDocument) throws {
        switch change {
        case .none: break
        case .moved: document.selection = 4..<4
        case .retyped:
            try document.replace("明日", at: 1..<3)
            document.selection = 1..<3
        case .protected: document.secure = true
        }
    }

    private func expected(_ change: Change) -> String {
        switch change {
        // Protection lets the text the user chose be compared, and no other.
        case .none, .protected: "前きょうう後"
        case .moved: "前今日後う"
        // As any key typed over a selection.
        case .retyped: "前う後"
        }
    }

    @Test(arguments: [false, true], Moment.allCases)
    func theKeyFollowsTheReadingOnlyWhereItWasRead(live: Bool, moment: Moment) throws {
        for change in Change.allCases {
            let rig = try CoreRig(FakeDocument("前今日後", selection: 1..<3), live: live)
            rig.clearLog()
            try reconvert(rig, at: moment) { driver in
                try make(change, driver.document)
                try driver.press(.text("う"), character: "u")
            }
            let document = rig.document
            #expect(document.text == expected(change), "\(change) \(rig.log)")
            let goesOn = change == .none || change == .protected
            let chosen = try #require(DocumentRange(location: 1, length: 2))
            #expect(document.markedText == (goesOn ? "きょうう" : "う"), "\(change)")
            #expect(rig.writes.count == 1 && document.protectedReadSpans.allSatisfy { $0 == chosen }, "\(change)")
            #expect(rig.log.filter { $0 == .reset }.count == (goesOn ? 0 : 1), "\(change)")
            document.secure = false
            try rig.press(.enter)
            #expect(document.text == expected(change) && document.mark == nil, "\(change)")
        }
    }

    // Once the write has begun the reading is in the field: the key goes on.
    @Test(arguments: [false, true])
    func aKeyAfterTheWriteGoesOnInTheMark(live: Bool) throws {
        let rig = try CoreRig(FakeDocument("前今日後", selection: 1..<3), live: live)
        rig.clearLog()
        rig.afterWrite = { try $0.press(.text("う"), character: "u") }
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("きょう"))
        #expect(rig.document.text == "前きょうう後" && rig.document.markedText == "きょうう", "\(rig.log)")
        #expect(!rig.log.contains(.reset))
    }

    // The same change after the key was compared, before its own answer is.
    @Test(arguments: [false, true], [Change.none, .moved])
    func aChangeWhileTheKeyIsSentTypesItAnew(live: Bool, change: Change) throws {
        let rig = try CoreRig(FakeDocument("前今日後", selection: 1..<3), live: live)
        try reconvert(rig, at: .comparing) { driver in
            driver.duringSend = { try make(change, $0.document) }
            try driver.press(.text("う"), character: "u")
        }
        #expect(rig.document.text == expected(change), "\(rig.log)")
    }

    // A second key overtakes the first before it is sent: the session is
    // still ahead of the field, and that is not forgotten.
    @Test(arguments: [false, true], [false, true])
    func aSecondKeyIsComparedToo(live: Bool, observing: Bool) throws {
        for change in [Change.none, .moved] {
            let rig = try CoreRig(FakeDocument("前今日後", selection: 1..<3), live: live)
            try reconvert(rig, at: .comparing) { driver in
                let event: CoreRig.Hook = { inner in
                    try make(change, inner.document)
                    try inner.press(.text("う"), character: "u")
                }
                if observing { driver.duringObservation = event } else { driver.beforeHostCall = event }
                try driver.press(.text("い"), character: "i")
            }
            #expect(rig.document.text == expected(change), "\(change) \(rig.log)")
        }
    }

    // Leaving before the key is sent: nothing of the reading is left.
    @Test(arguments: [false, true], [false, true])
    func leavingBeforeTheKeyIsSentDropsTheReading(live: Bool, observing: Bool) throws {
        let rig = try CoreRig(FakeDocument("前今日後", selection: 1..<3), live: live)
        try reconvert(rig, at: .comparing) { driver in
            let event: CoreRig.Hook = { try $0.notify(.deactivate($0.owner)) }
            if observing { driver.duringObservation = event } else { driver.beforeHostCall = event }
            try driver.press(.text("い"), character: "i")
        }
        let document = rig.document
        try rig.activate(document)
        document.selection = 4..<4
        try rig.press(.text("う"), character: "u")
        #expect(document.text == "前今日後う" && document.markedText == "う", "\(rig.log)")
    }

    // Kana starts nothing from the reading: it is dropped with no text lost.
    @Test(arguments: [false, true])
    func kanaLeavesTheSelection(live: Bool) throws {
        let rig = try CoreRig(FakeDocument("前今日後", selection: 1..<3), live: live)
        try reconvert(rig, at: .comparing) { try $0.press(.kana) }
        #expect(rig.document.text == "前今日後" && rig.document.mark == nil && rig.session.reading.isEmpty)
    }

    // #402. Without a mark the session has nothing to drop.
    @Test(arguments: [false, true], [false, true])
    func aToolsTextLeavesNoReadingBehind(live: Bool, marked: Bool) throws {
        let rig = try CoreRig(live: live)
        if marked { try rig.press(.text("かり")) }
        rig.clearLog()
        try rig.notify(.toolResult(rig.owner, scriptedReply(commit: "日本", consumed: nil)))
        #expect(rig.document.text == "前日本後" && rig.document.mark == nil)
        #expect(rig.log.filter { $0 == .reset }.count == (marked ? 1 : 0))
        try rig.press(.text("う"), character: "u")
        #expect(rig.document.text == "前日本う後" && rig.document.markedText == "う")
    }
}
