// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// A selection is reconverted only where it still is, and replaced once.
@MainActor
struct ReconversionTests {
    @Test(arguments: [false, true], [false, true])
    func reconvertResultReplacesTheSelectionOnlyOnce(live: Bool, reportsMark: Bool) throws {
        let doc = FakeDocument("前あ後", selection: 1..<2)
        doc.reportedMark = reportsMark ? .absent : .unavailable
        let rig = try CoreRig(doc, live: live)
        try rig.notify(.reedit(rig.owner), reply: scriptedReply(commit: "foo"))
        #expect(doc.text == "前foo後")
        #expect(rig.writes.count == 1)
        let destination = try #require(DocumentRange(location: 1, length: 1))
        #expect(rig.writes.first?.target == .selection(destination))
        doc.selection = 5..<5
        try rig.key(.character, scriptedReply(commit: "う"))
        #expect(doc.text == "前foo後う")
    }

    @Test(arguments: [false, true], [false, true])
    func reconvertChecksTheSelectionAndItsTextAfterTheResponse(live: Bool, moved: Bool) throws {
        let doc = FakeDocument("前日本後", selection: 1..<3)
        let rig = try CoreRig(doc, live: live)
        rig.duringSend = { _ in
            if moved { doc.selection = 4..<4 } else {
                try doc.replace("東京", at: 1..<3)
                doc.selection = 1..<3
            }
        }
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("にほん"))
        #expect(rig.log.filter { $0 == .reconvert || $0 == .reset } == [.reconvert, .reset])
        #expect(rig.writes.isEmpty)
        #expect(doc.mark == nil)
        #expect(doc.text == (moved ? "前日本後" : "前東京後"))
    }

    @Test(arguments: [false, true])
    func reconvertWithoutTextNeverReplacesAnEarlierSelection(_ live: Bool) throws {
        // The integrated three cases plus a present but empty Result.
        for response in [scriptedReply(), scriptedReply(consumed: false), scriptedReply(""),
                         scriptedReply(commit: "")] {
            let doc = FakeDocument("前あ\nい後", selection: 1..<4)
            let rig = try CoreRig(doc, live: live)
            try rig.notify(.reedit(rig.owner), reply: response)
            #expect(rig.log.contains(.reconvert))
            #expect(rig.writes.isEmpty)
            #expect(doc.text == "前あ\nい後")
            doc.selection = 5..<5
            try rig.key(.character, scriptedReply(commit: "う"))
            #expect(doc.text == "前あ\nい後う")
        }
    }

    @Test(arguments: [false, true])
    func replacementRangeIsUsedOnceForTheMarkedText(_ live: Bool) throws {
        let doc = FakeDocument("前肩がこる後", selection: 1..<5)
        let rig = try CoreRig(doc, live: live)
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("肩がこる"))
        #expect(doc.mark == 1..<5)
        try rig.notify(.cursor(rig.owner))
        #expect(doc.text == "前肩がこる後")
        try rig.key(.escape, scriptedReply("かたがこる"))
        #expect(doc.text == "前かたがこる後")
        try rig.key(.return, scriptedReply(commit: "肩が凝る"))
        #expect(doc.text == "前肩が凝る後")
        #expect(doc.mark == nil)
        #expect(rig.writes.filter { if case .selection = $0.target { true } else { false } }.count == 1)
    }

    @Test(arguments: [false, true], ["日本", "nihon"])
    func explicitReconversionAcceptsAnUnavailableInitialMark(live: Bool, word: String) throws {
        let end = 1 + word.utf16.count
        let doc = FakeDocument("前" + word + "後", selection: 1..<end)
        doc.reportedMark = .unavailable
        let rig = try CoreRig(doc, live: live)
        try rig.notify(.reedit(rig.owner), reply: scriptedReply(word))
        #expect(doc.markedText == word)
        doc.reportedMark = nil
        try rig.key(.space, scriptedReply("日本"))
        try rig.key(.return, scriptedReply(commit: "日本"))
        #expect(doc.text == "前日本後")
        #expect(doc.mark == nil)
        #expect(!rig.log.contains(.delegate))
    }

    // Without a mark there is no conversion to continue. Space is then the
    // ordinary key and replaces the selection, whatever happened before it.
    @Test(arguments: [false, true], [false, true])
    func reconvertRejectedMarkLeavesSpaceOrdinary(live: Bool, refuses: Bool) throws {
        let doc = FakeDocument("前日本後", selection: 1..<3)
        let rig = try CoreRig(doc, live: live)
        rig.nextWriteApplies = !refuses
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("日本", live: live))
        #expect(rig.log.filter { $0 == .reconvert || $0 == .mark } == [.reconvert, .mark])
        try #require(doc.text == "前日本後")
        try #require(doc.mark == (refuses ? nil : 1..<3))
        if refuses { try #require(doc.selection == 1..<3) }
        let reply = refuses ? scriptedReply(commit: "　", live: live) : scriptedReply("二本", live: live)
        rig.converter.replyIfKeySent = reply
        let answer = try rig.key(.space)
        let sends = rig.log.filter { $0 == .key }.count
        #expect(sends == 1)
        #expect(answer == .consumed)
        #expect(!rig.log.contains(.delegate))
        #expect(doc.selection == (refuses ? 2..<2 : 3..<3))
        #expect(doc.text == (refuses ? "前　後" : "前二本後"), "本文 \(doc.text.debugDescription)")
        #expect(doc.mark == (refuses ? nil : 1..<3))
        #expect(rig.log.filter { $0 == .commit }.count == (refuses ? 1 : 0))
    }

    @Test(arguments: [false, true], [false, true])
    func reconvertResponseCannotReplaceOrResetANewerEdit(live: Bool, composing: Bool) throws {
        let doc = FakeDocument("前日本後", selection: 1..<3)
        let rig = try CoreRig(doc, live: live)
        rig.duringSend = { driver in
            try #require(driver.log.last == .reconvert)
            let newer = composing ? scriptedReply("あ", live: live) : scriptedReply(commit: "東京", live: live)
            try driver.key(.character, newer)
        }
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("にほん", live: live))
        #expect(!rig.log.contains(.reset))
        #expect(rig.writes.count == 1)
        #expect(doc.text == (composing ? "前あ後" : "前東京後"))
        #expect(doc.mark == (composing ? 1..<2 : nil))
        #expect(rig.core.phase.mark?.text == (composing ? "あ" : nil))
        // The late reading must not surface with the next key either.
        try rig.key(.character, scriptedReply(composing ? "あい" : "い", live: live), character: "i")
        #expect(doc.text == (composing ? "前あい後" : "前東京い後"))
        #expect(doc.markedText == (composing ? "あい" : "い"))
    }
}
