// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

@MainActor
struct FollowingInputRegressionTests {
    private func split(live: Bool, beforeSend: @escaping CoreRig.Hook) throws -> CoreRig {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        rig.clearLog()
        rig.beforeWrite = { driver in
            let answer = try driver.press(.text("う"), character: "u")
            #expect(answer == .consumed)
        }
        rig.afterWrite = { $0.afterWrite = { $0.beforeSend = beforeSend } }
        let reply = scriptedReply("い", commit: "かり", live: live, replayKeyAfterCommit: true)
        let answer = try rig.key(.character, reply, character: "i")
        #expect(answer == .consumed && !rig.log.contains(.delegate))
        #expect(!rig.log.contains(.finish(.passThrough)))
        return rig
    }

    @Test(arguments: [false, true])
    func changedTextAtTheSameMarkSurvivesTheNextKey(live: Bool) throws {
        var changed = false
        let rig = try split(live: live) { driver in
            let doc = driver.document
            let mark = try #require(doc.mark)
            let caret = doc.selection
            try #require(doc.markedText == "い")
            try doc.replace("あ", at: mark, cursor: 1..<1)
            try #require(doc.selection == caret && doc.mark == mark)
            changed = true
        }
        try #require(changed)
        #expect(rig.log.filter { $0 == .key }.count == 1)
        #expect(rig.document.text == "前かりあ後")
        try rig.press(.text("え"), character: "e")
        #expect(rig.document.text == "前かりあえ後" && rig.document.markedText == "え")
        try rig.press(.enter)
        #expect(rig.document.text == "前かりあえ後" && rig.document.mark == nil)
    }

    @Test(arguments: [false, true])
    func failedRestoreCannotRetryAtTheMovedCaret(live: Bool) throws {
        var moved = false
        let rig = try split(live: live) { driver in
            try #require(driver.document.markedText == "い")
            driver.converter.replyIfKeySent = scriptedReply(consumed: nil, sent: false, error: .restoreFailed)
            driver.afterWrite = { recovering in
                let doc = recovering.document
                try #require(doc.text == "前かりい後" && doc.mark == nil)
                doc.selection = doc.length..<doc.length
                moved = true
            }
        }
        #expect(!moved && rig.document.markedText == "い")
        // As in SeparateSelectionTests, keep the moved selection when
        // the next physical key ends the old mark.
        rig.afterWrite = { driver in
            try #require(driver.document.mark == nil && driver.document.text == "前かりい後")
            driver.document.selection = 5..<5
        }
        rig.document.selection = 5..<5
        #expect(rig.document.text == "前かりい後" && rig.document.selection == 5..<5)
        #expect(rig.log.filter { $0 == .key }.count == 2)
        try rig.press(.text("え"), character: "e")
        try rig.press(.enter)
        #expect(rig.document.text == "前かりい後え" && rig.document.mark == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func typingAtTheToolResetFollowsTheWaitingKey(live: Bool, nested: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        rig.clearLog()
        var first: Disposition?, second: Disposition?
        let typeU: CoreRig.Hook = { first = try $0.press(.text("う"), character: "u") }
        let typeE: CoreRig.Hook = { second = try $0.press(.text("え"), character: "e") }
        if nested {
            rig.beforeWrite = typeU
            rig.afterWrite = { driver in
                driver.beforeSend = { resetting in
                    try #require(resetting.document.text == "前日本後" && !resetting.log.contains(.reset))
                    try typeE(resetting)
                }
            }
        }
        try rig.notify(.toolResult(rig.owner, scriptedReply(commit: "日本", consumed: nil)))
        if !nested {
            try typeU(rig)
            try typeE(rig)
        }
        #expect(first == .consumed && second == .consumed && !rig.log.contains(.delegate))
        #expect(rig.document.text == "前日本うえ後" && rig.document.markedText == "うえ")
        #expect(rig.log.filter { $0 == .key || $0 == .reset } == [.reset, .key, .key])
        try rig.press(.text("お"), character: "o")
        try rig.press(.enter)
        #expect(rig.document.text == "前日本うえお後" && rig.document.mark == nil)
    }

    @Test(arguments: [false, true])
    func failedToolResetCannotReleaseWaitingKeys(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        rig.clearLog()
        rig.beforeWrite = { driver in
            let disposition = try driver.press(.text("う"), character: "u")
            #expect(disposition == .consumed)
        }
        rig.converter.resetSucceeds = false
        try rig.notify(.toolResult(rig.owner, scriptedReply(commit: "日本", consumed: nil)))
        #expect(rig.document.text == "前日本後" && rig.document.mark == nil)
        #expect(rig.log.contains(.reset) && !rig.log.contains(.key) && !rig.log.contains(.delegate))
    }
}
