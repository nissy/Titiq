// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// What arrives while a field is first looked at or prepared.
@MainActor
struct FieldPreparationTests {
    @Test(arguments: [false, true], [false, true])
    func submitDuringInitialObservationKeepsTheFirstKey(live: Bool, submit: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        if submit {
            doc.onMarkRead = {
                doc.onMarkRead = nil
                #expect(rig.log == [.observe])
                do { try rig.notify(.submit(rig.owner)) } catch { Issue.record(error) }
            }
        }
        let first = try rig.press(.text("あ"))
        #expect(first == .consumed)
        #expect(doc.markedText == "あ")
        #expect(rig.log.filter { $0 == .key || $0 == .submit || $0 == .delegate } == [.key])
        try rig.press(.text("い"), character: "i")
        #expect(doc.text == "前あい後")
        #expect(doc.mark == 1..<3)
        #expect(doc.selection == 3..<3)
        try rig.press(.enter)
        #expect(doc.text == "前あい後")
        #expect(doc.mark == nil)
        #expect(rig.session.commits == 1)
        #expect(rig.log.filter { $0 == .finish(.consumed) }.count == 3)
    }

    @Test(arguments: [false, true], [false, true])
    func newInputRetiresAnOutstandingSettingsRefresh(live: Bool, switchField: Bool) throws {
        let rig = try CoreRig(live: live)
        let first = rig.document
        try rig.press(.text("あ"))
        guard case .perform(.refreshSettings(let token, let caps)) = rig.step(.mode(rig.owner, .direct))
        else { throw CoreRig.Failure.unexpectedCommand }
        #expect(caps == first.capabilities)
        if switchField {
            let second = FakeDocument("別欄")
            second.capabilities = [.surroundingText]
            try rig.activate(second)
        }
        let answer = try rig.press(.text("い"), character: "i")
        #expect(answer == .consumed)
        let stale = InputSettings(mode: .hiragana, liveConversion: !live,
                                  correctionContext: false, yenAsBackslash: true)
        try rig.notify(.host(token, .settingsRefreshed(stale)))
        #expect(rig.core.mode == .hiragana)
        #expect(rig.core.settings.liveConversion == live)
        #expect(rig.core.capabilities == rig.document.capabilities)
        #expect(rig.document.markedText == (switchField ? "い" : "あい"))
        try rig.press(.enter)
        #expect(first.text == (switchField ? "前あ後" : "前あい後"))
        #expect(rig.document.text == (switchField ? "別い欄" : "前あい後"))
        #expect(rig.document.mark == nil)
        #expect(rig.session.commits == 1)
    }

    enum PreparationNotice: CaseIterable { case none, submit, click, failure }

    @Test(arguments: [false, true], PreparationNotice.allCases)
    func preparingANewFieldKeepsItsSettings(live: Bool, notice: PreparationNotice) throws {
        let rig = try CoreRig(live: !live, probe: true)
        let first = rig.document
        try rig.press(.text("あ"))
        rig.clearLog()
        let second = FakeDocument("別欄")
        second.capabilities.remove(.selectedRange)
        let fresh = InputSettings(mode: .hiragana, liveConversion: live,
                                  correctionContext: false, yenAsBackslash: true)
        rig.preparedSettings = notice == .failure ? nil : fresh
        rig.duringPrepare = { driver in
            try #require(driver.log == [.reset, .prepare])
            switch notice {
            case .none, .failure: break
            case .submit: try driver.notify(.submit(driver.owner))
            case .click: try driver.notify(.click(driver.owner))
            }
        }
        try rig.activate(second)
        #expect(rig.log == [.reset, .prepare])
        if notice == .failure {
            let early = try rig.press(.text("あ"))
            #expect(early == .passThrough)
            #expect(rig.log == [.reset, .prepare, .finish(.passThrough), .delegate])
            #expect(second.text == "別a欄")
            #expect(second.mark == nil)
            rig.preparedSettings = fresh
            try rig.activate(second)
            #expect(rig.log.filter { $0 == .prepare }.count == 2)
        }
        let answer = try rig.press(.text("い"), character: "i")
        #expect(answer == .consumed)
        let context = try #require(rig.requests.last?.context)
        #expect(context.settings.liveConversion == live)
        #expect(!context.settings.correctionContext)
        #expect(context.settings.yenAsBackslash)
        #expect(context.capabilities == second.capabilities)
        #expect(rig.log.filter { $0 == .key || $0 == .testKey || $0 == .submit } == [.key])
        let expected = notice == .failure ? "別aい欄" : "別い欄"
        #expect(second.text == expected)
        #expect(second.mark == (notice == .failure ? 2..<3 : 1..<2))
        try rig.press(.enter)
        #expect(second.text == expected)
        #expect(second.mark == nil)
        #expect(second.selectedRangeReads == 0)
        #expect(first.text == "前あ後")
        #expect(first.mark == 1..<2)
        #expect(rig.session.commits == 1)
    }
}
