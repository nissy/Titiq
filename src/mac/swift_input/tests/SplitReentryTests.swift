// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// What arrives while a split is written: another field or controller, a
// second activation, a request.
@MainActor
struct SplitReentryTests: SplitFixture {
    @Test(arguments: [false, true])
    func splitCommitDoesNotFollowAReusedControllerToAnotherField(_ live: Bool) throws {
        let rig = try start(live)
        let first = rig.document
        rig.afterWrite = { $0.document.selection = 3..<4 }
        try split(rig)
        let other = FakeDocument("前この後", selection: 3..<3)
        try rig.activate(other)
        try rig.key(.character, scriptedReply("い"))
        #expect(other.text == "前このい後")
        #expect(first.text == "前この後")
        first.selection = 3..<3
        try rig.activate(first)
        try rig.key(.character, scriptedReply("う"))
        #expect(first.text == "前このう後")
        #expect(rig.log.filter { $0 == .commit }.count == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func splitCommitCannotResumeAfterAnotherControllerTakesFocus(live: Bool, duringInsert: Bool) throws {
        let world = try OwnershipTests.World(live: live)
        let rig = world.first
        let doc = FakeDocument()
        let other = FakeDocument("別欄")
        try #require(try world.activate(rig, doc))
        try rig.key(.character, scriptedReply("この箸"))
        rig.clearLog()
        rig.afterWrite = { _ in
            doc.selection = 3..<4
            if duringInsert { try #require(try world.activate(world.second, other)) }
        }
        try split(rig)
        if !duringInsert { try #require(try world.activate(world.second, other)) }
        try #require(!rig.core.active && world.second.core.active)
        doc.selection = 3..<3
        try #require(try world.activate(rig, doc))
        try rig.key(.character, scriptedReply("い"))
        #expect(other.text == "別欄" && other.mark == nil)
        #expect(doc.text == "前このい後")
        #expect(rig.log.filter { $0 == .reset }.count == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func splitCommitBlocksOthersOnceItsWriteBegins(live: Bool, duringLookup: Bool) throws {
        let rig = try CoreRig(live: live)
        let page = samplePage(.conversion, ["この箸"], focus: 0)
        try rig.key(.character, scriptedReply("この箸", candidates: page, live: live))
        let old = try #require(rig.display.page)
        let action = CandidateAction(list: old.list, kind: .select, category: .conversion, id: 0, value: "この箸")
        rig.clearLog()
        let native: CoreRig.Hook = { driver in
            let chosen = duringLookup ? 4..<5 : 3..<4
            driver.document.selection = chosen
            if duringLookup {
                try driver.notify(.submit(driver.owner))
                try driver.notify(.toolResult(driver.owner, scriptedReply(commit: "箸", undoID: 2)))
                // The field keeps the separate selection when the old mark
                // is committed unchanged. Only then can the key replace it.
                driver.afterWrite = { nested in
                    try #require(nested.document.mark == nil && nested.document.text == "前この箸後")
                    nested.document.selection = chosen
                }
                #expect(try driver.key(.character, scriptedReply("い", live: live)) == .consumed)
                try driver.notify(.candidate(old.token, action))
                // The edit of that key, not the one left outside, answers now.
                try driver.notify(.submit(driver.owner), reply: scriptedReply(commit: "い", live: live))
                return
            }
            let answer = try driver.key(.character, character: "i")
            #expect(answer == .passThrough)
            try driver.notify(.candidate(old.token, action))
            try driver.notify(.submit(driver.owner))
            try driver.notify(.toolResult(driver.owner, scriptedReply(commit: "箸", undoID: 2)))
            driver.document.selection = 3..<3
        }
        if duringLookup { rig.beforeWrite = native } else { rig.afterWrite = native }
        try rig.key(.character, scriptedReply("箸", commit: "この"))
        #expect(rig.document.text == (duringLookup ? "前この箸い" : "前このi"))
        #expect(rig.document.mark == nil)
        #expect(!rig.log.contains(.candidate))
        // Before the write, end the old mark before submitting the new one.
        #expect(rig.log.filter { $0 == .commit }.count == (duringLookup ? 2 : 1))
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        #expect(rig.log.filter { $0 == .key }.count == (duringLookup ? 2 : 1))
    }

    @Test(arguments: [false, true], [false, true])
    func splitCommitBlocksReentrantRequestsWhileMarkingItsRemainder(live: Bool, deferred: Bool) throws {
        let rig = try start(live)
        let nested: CoreRig.Hook = { driver in
            #expect(driver.document.mark == 3..<4)
            driver.document.selection = 4..<5
            let answer = try driver.key(.character, character: "b")
            #expect(answer == .consumed)
            try driver.notify(.toolResult(driver.owner, scriptedReply(commit: "箸", undoID: 2)))
        }
        rig.afterWrite = { driver in
            if deferred { driver.document.selection = 3..<4 } else { driver.afterWrite = nested }
        }
        try splitDuringNativeInput(rig, live: live)
        if deferred {
            try #require(rig.document.text == "前この後")
            rig.document.selection = 3..<3
            // The first attempt never issued a permit. Deliver the nested
            // key from the actual setMarkedText call on the following key.
            rig.afterWrite = nested
            let answer = try rig.key(.character)
            #expect(answer == .consumed)
        }
        #expect(rig.document.text == "前この箸b")
        #expect(rig.document.mark == nil)
        #expect(!rig.log.contains(.delegate))
        #expect(rig.log.filter { $0 == .key }.count == 1)
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        try rig.press(.text("う"), character: "u")
        #expect(rig.document.markedText == "う")
        try rig.press(.enter)
        #expect(rig.document.text == "前この箸bう")
        #expect(rig.document.mark == nil)
        #expect(rig.session.commits == 2)
    }

    @Test(arguments: [false, true], [false, true])
    func protectedReturnAfterFieldSwitchPreservesChangedMark(live: Bool, secure: Bool) throws {
        let rig = try start(live, text: "きょう", replyLive: live)
        let first = rig.document
        let second = FakeDocument("別欄")
        try rig.activate(second)
        try first.replace("あした", cursor: 3..<3)
        try #require(first.mark == 1..<4 && first.selection == 4..<4)
        let selections = first.selectedRangeReads
        let reads = first.textReads
        first.secure = secure
        rig.clearLog()
        try rig.activate(first)
        #expect(rig.writes.isEmpty)
        let answer = try rig.key(.character, scriptedReply("い", live: live), character: "i")
        #expect(answer == .consumed)
        #expect(first.text == "前あしたい後", "本文 \(first.text.debugDescription)")
        #expect(first.mark == 4..<5)
        #expect(first.selection == 5..<5)
        #expect(second.text == "別欄")
        #expect(second.mark == nil)
        #expect(second.selection == 1..<1)
        #expect(rig.log.filter { $0 == .key || $0 == .commit || $0 == .mark } == [.commit, .key, .mark])
        if secure {
            #expect(first.selectedRangeReads == selections)
            #expect(first.textReads == reads)
            #expect(rig.requests.last?.context.text == .protected)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func splitCommitSurvivesRepeatedActivationDuringInsert(live: Bool, moved: Bool) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        rig.afterWrite = { driver in
            try #require(doc.text == "前この後" && doc.mark == nil)
            doc.selection = moved ? 4..<4 : 3..<3
            try driver.activate(doc)
        }
        try split(rig, live: live)
        let inspect: CoreRig.Hook = { driver in
            #expect(driver.log.last == .key)
            #expect(doc.text == (moved ? "前この後" : "前この箸後"), "送信時 \(doc.text.debugDescription)")
            #expect(doc.mark == (moved ? nil : 3..<4))
            #expect(doc.selection == 4..<4)
        }
        rig.duringSend = { driver in
            if driver.log.last == .reset {
                driver.duringSend = inspect
            } else {
                try inspect(driver)
            }
        }
        let answer = try rig.key(.character, scriptedReply(moved ? "い" : "箸い", live: live), character: "i")
        #expect(answer == .consumed)
        let sends = rig.log.filter { $0 == .key || $0 == .reset }
        #expect(sends == (moved ? [.key, .reset, .key] : [.key, .key]), "送信順 \(sends)")
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(doc.text == (moved ? "前この後い" : "前この箸い後"))
        #expect(doc.mark == (moved ? 4..<5 : 3..<5))
        #expect(doc.selection == 5..<5)
    }

    @Test(arguments: [false, true])
    func activationBeforePrefixMutationRestoresTheSuffixAtTheVerifiedCaret(live: Bool) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        rig.duringWrite = { driver in
            try #require(doc.markedText == "この箸")
            try driver.activate(doc)
        }
        try split(rig, live: live)
        rig.duringSend = { driver in
            #expect(driver.log.last == .key)
            #expect(doc.markedText == "箸")
            #expect(doc.text == "前この箸後")
        }
        try #require(rig.session.reading == "箸")
        try rig.press(.text("い"))
        try rig.press(.enter)
        #expect(doc.text == "前この箸い後")
        #expect(doc.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == 2)
        #expect(!rig.log.contains(.reset))
    }

    // splitNextKeyChoosesTheCurrentRecoveryRecordOnce: kChangesField.
    // Compare direct activation with InputDriver's deactivate-then-activate.
    @Test(arguments: [false, true], [false, true])
    func switchingFieldsWhileReadingTheSplitMarkRetiresTheKey(live: Bool, secure: Bool) throws {
        for deactivateFirst in [false, true] {
            let rig = try start(live, replyLive: live)
            try split(rig, live: live)
            let first = rig.document
            let firstField = rig.owner.field
            try #require(first.text == "前この箸後" && first.mark == 3..<4)
            try #require(rig.core.candidate != nil)
            let other = FakeDocument("別欄", selection: 1..<1)
            first.selection = 4..<4
            first.secure = secure
            other.secure = secure
            let baseline = (selections: first.selectedRangeReads, text: first.textReads)
            rig.clearLog()
            first.onMarkRead = {
                first.onMarkRead = nil
                do {
                    try rig.activate(other, deactivateFirst: deactivateFirst)
                } catch { Issue.record(error) }
            }
            defer { first.onMarkRead = nil }
            let answer = try rig.key(.character, character: "i")
            #expect(answer == .consumed)
            #expect(rig.log.filter { $0 == .finish(.consumed) }.count == 1)
            let owner = try #require(rig.core.owner)
            try #require(rig.core.active && rig.document === other && owner.field != firstField)
            #expect(rig.log.filter { $0 == .reset }.count == 1)
            #expect(rig.requests.count == 1)
            #expect(rig.requests.first?.token.owner == owner)
            #expect(!rig.log.contains(.key))
            #expect(!rig.log.contains(.delegate))
            #expect(rig.writes.isEmpty)
            #expect(rig.core.candidate == nil)
            if deactivateFirst { #expect(rig.display.page == nil) }
            #expect(first.text == "前この箸後")
            #expect(first.mark == 3..<4)
            #expect(first.selection == 4..<4)
            #expect(other.text == "別欄")
            #expect(other.mark == nil)
            #expect(other.selection == 1..<1)
            if secure { expectNoProtectedReads(first, other, since: baseline) }

            try expectFreshInput(in: rig, owner: owner, leaving: first)
            if secure { expectNoProtectedReads(first, other, since: baseline) }
        }
    }

    private func expectNoProtectedReads(_ first: FakeDocument, _ other: FakeDocument,
                                        since baseline: (selections: Int, text: Int)) {
        #expect(first.selectedRangeReads == baseline.selections)
        #expect(first.textReads == baseline.text)
        #expect(other.selectedRangeReads == 0)
        #expect(other.textReads == 0)
    }
}

extension SplitReentryTests {
    private func expectFreshInput(in rig: CoreRig, owner: Owner, leaving first: FakeDocument) throws {
        let other = rig.document
        // Use the fake session's reading to detect a leaked suffix, rather
        // than supplying a fixed reply for this fresh key.
        rig.clearLog()
        let next = try rig.press(.text("う"), character: "u")
        #expect(next == .consumed)
        #expect(rig.requests.count == 1)
        #expect(rig.requests.first?.token.owner == owner)
        #expect(rig.log.filter { $0 == .key }.count == 1)
        #expect(rig.log.filter { $0 == .mark || $0 == .commit } == [.mark])
        #expect(!rig.log.contains(.delegate))
        #expect(first.text == "前この箸後")
        #expect(first.mark == 3..<4)
        #expect(first.selection == 4..<4)
        #expect(other.text == "別う欄")
        #expect(other.mark == 1..<2)
    }
}

extension SplitReentryTests {
    @Test(arguments: [false, true], [false, true])
    func aPendingKeyCannotCrossFieldsBeforeReset(live: Bool, atObservation: Bool) throws {
        let rig = try start(live)
        let first = rig.document
        rig.afterWrite = { $0.document.selection = 3..<4 }
        try split(rig)
        let other = FakeDocument("別欄")
        rig.clearLog()
        let move: CoreRig.Hook = { try $0.activate(other) }
        if atObservation { rig.duringObservation = move } else { rig.beforeSend = move }
        #expect(try rig.key(.character, character: "i") == .consumed)
        #expect(rig.document === other && rig.writes.isEmpty)
        #expect(!rig.log.contains(.key) && !rig.log.contains(.delegate))
        #expect(first.text == "前この後" && first.mark == nil && first.selection == 3..<4)
        #expect(other.text == "別欄" && other.mark == nil)
    }
}
