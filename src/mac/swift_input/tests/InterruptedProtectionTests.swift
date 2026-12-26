// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// Protection that starts or ends around an interrupted mark: protected text
// is neither read nor written over.
@MainActor
struct InterruptedProtectionTests: InterruptedFixture {
    @Test(arguments: [false, true], [false, true])
    func failedReplayDoesNotReinsertAnAlreadyProtectedMark(live: Bool, selected: Bool) throws {
        let position = selected ? 5..<7 : 7..<7
        let doc = FakeDocument("前後段")
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("きょうは"))
        rig.clearLog()
        let reads = doc.selectedRangeReads
        doc.secure = true
        rig.duringSend = { _ in
            doc.mark = nil
            doc.selection = position
        }
        let answer = try rig.key(.return, failed)
        #expect(answer == .consumed)
        #expect(rig.requests.map(\.context.text) == [.protected])
        #expect(rig.writes.isEmpty)
        #expect(doc.selectedRangeReads == reads)
        #expect(doc.protectedReads == 0)
        #expect(doc.text == "前きょうは後段")
        #expect(doc.selection == position)
        #expect(doc.mark == nil)
    }

    @Test(arguments: [false, true])
    func failedReplayDoesNotReadOrEditAfterSecureInputStarts(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("きょうは"))
        rig.clearLog()
        rig.duringSend = { $0.document.secure = true }
        let answer = try rig.key(.character, failed, character: "i")
        #expect(answer == .consumed)
        #expect(rig.requests.count == 1)
        #expect(rig.document.protectedReads == 0)
        #expect(rig.writes.isEmpty)
        #expect(rig.document.text == "前きょうは後")
        #expect(rig.document.mark == 1..<5)
    }

    @Test(arguments: [false, true], [false, true])
    func protectedReturnCannotReplaceAnUnverifiableMark(live: Bool, unsupported: Bool) throws {
        let doc = FakeDocument()
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("きょう"))
        try rig.deactivate()
        try doc.replace("あした", cursor: 3..<3)
        let reads = doc.selectedRangeReads
        doc.secure = true
        if unsupported { doc.capabilities.remove(.explicitReplacement) } else { rig.nextWriteApplies = false }
        rig.clearLog()
        try rig.activate(doc)
        let answer = try rig.drive(.key(rig.owner, .character), reply: nil, then: nil)
        #expect(answer == .passThrough)
        #expect(rig.log.filter { $0 == .reset || $0 == .key } == [.reset])
        #expect(rig.writes.count == (unsupported ? 0 : 1))
        #expect(doc.text == "前あした後")
        #expect(doc.mark == 1..<4)
        #expect(doc.selectedRangeReads == reads)
        #expect(doc.protectedReads == 0)
    }

    @Test(arguments: [false, true])
    func failedReplayStopsWhenProtectionStartsDuringCaretRead(live: Bool) throws {
        let doc = FakeDocument("前後段")
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("きょうは"))
        rig.clearLog()
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)) else {
            throw CoreRig.Failure.unexpectedCommand
        }
        // A protection transition revokes the selection before dispatch. The
        // field is looked at once more under the new protection (#257).
        doc.secure = true
        guard case .perform(.observe(let again)) = rig.step(.host(token, .observed(.changed))),
              case .perform(.send(let request)) = rig.step(.host(again, .observed(doc.observation))),
              case .key = request.kind, rig.core.beginRequest(request) else {
            throw CoreRig.Failure.unexpectedCommand
        }
        #expect(request.context.text == .protected)
        doc.mark = nil
        doc.selection = 5..<7
        let result = rig.accept(failed, for: request, protection: .protected)
        let answer = try rig.drive(result, reply: nil, then: nil)
        #expect(answer == .consumed)
        #expect(doc.text == "前きょうは後段")
        #expect(doc.selection == 5..<7)
        #expect(doc.mark == nil)
        #expect(doc.protectedReads == 0)
        #expect(rig.writes.isEmpty)
        #expect(!rig.log.contains(.check))
    }

    // The successful protected rows of ReturningWithAMarkResumesOnlyTheSameReading.
    // A replacement-capable client must finish even an edited mark without
    // disclosing it to the IME or replacing it with its former spelling.
    @Test(arguments: [false, true], [false, true])
    func protectedReturnEndsOnlyTheOriginalMark(live: Bool, changed: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("きょう"))
        try rig.deactivate()
        let current = changed ? "あした" : "きょう"
        if changed { try doc.replace(current, cursor: 3..<3) }
        let reads = doc.selectedRangeReads
        doc.secure = true
        rig.clearLog()
        try rig.activate(doc)
        #expect(rig.writes.isEmpty)
        try rig.key(.character, scriptedReply("い"), character: "i")
        let end = try #require(DocumentRange(location: 4, length: 0))
        #expect(rig.writes.first?.target == .selection(end))
        #expect(rig.log.filter { $0 == .reset || $0 == .commit || $0 == .key || $0 == .mark }
                == [.reset, .commit, .key, .mark])
        #expect(doc.text == "前" + current + "い後")
        #expect(doc.mark == 4..<5)
        #expect(doc.selectedRangeReads == reads)
        #expect(doc.protectedReads == 0)
    }

    @Test(arguments: [false, true], [false, true])
    func protectionDuringFailedReplayPreservesTheApplicationsSpelling(live: Bool, changed: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.press(.text("日本"))
        try #require(doc.mark == 1..<3)
        rig.clearLog()
        rig.duringSend = { driver in
            try #require(driver.log.last == .key)
            if changed { try doc.replace("東京", cursor: 2..<2) }
            doc.secure = true
        }
        let answer = try rig.key(.return, failed)
        #expect(answer == .consumed)
        let surviving = changed ? "前東京" : "前日本"
        try #require(doc.text == surviving + "後" && doc.mark == 1..<3)
        #expect(rig.writes.isEmpty)
        let reads = (doc.selectedRangeReads, doc.textReads)
        let next = try rig.press(.text("い"), character: "i")
        #expect(next == .consumed)
        #expect(rig.requests.last?.context.text == .protected)
        #expect(doc.text == surviving + "い後")
        #expect(doc.mark == 3..<4)
        #expect(doc.selection == 4..<4)
        try rig.press(.enter)
        #expect(doc.text == surviving + "い後")
        #expect(doc.mark == nil)
        #expect(doc.selectedRangeReads == reads.0)
        #expect(doc.textReads == reads.1)
        #expect(rig.session.commits == 1)
        #expect(rig.session.lastCommit == nil)
        #expect(rig.log.filter { $0 == .key }.count == 3)
    }

    @Test(arguments: [false, true])
    func protectedRemainderDoesNotRestoreAnUnconfirmedSpelling(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.press(.text("この箸"))
        rig.afterWrite = { rig in
            rig.afterWrite = { _ in
                try #require(doc.markedText == "箸")
                try doc.replace("橋", at: 3..<4, cursor: 1..<1)
                doc.secure = true
            }
        }
        try rig.key(.other, scriptedReply("箸", commit: "この"))
        try #require(doc.text == "前この橋後" && doc.markedText == "橋")
        let reads = (doc.selectedRangeReads, doc.textReads)
        try rig.press(.text("い"), character: "i")
        #expect(doc.text == "前この橋い後")
        #expect(doc.selectedRangeReads == reads.0 && doc.textReads == reads.1)
    }

    // Re-read the field after the protected write has completed, not while
    // the SDK is still carrying out or verifying that write.
    @Test(arguments: [false, true], [false, true])
    func retryKeepsProtectionObservedByTheFailedKey(live: Bool, releases: Bool) throws {
        let doc = FakeDocument()
        doc.secure = true
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("あい", live: live))
        try #require(doc.secure && doc.text == "前あい後" && doc.mark == 1..<3)
        try #require(rig.requests.map(\.context.text) == [.protected])
        let originalReads = (selection: doc.selectedRangeReads, text: doc.textReads)
        rig.clearLog()

        let observe = try finishProtectedReplayMark(in: rig)
        try #require(doc.secure && doc.text == "前あい後" && doc.mark == nil && doc.selection == 3..<3)
        #expect(doc.selectedRangeReads == originalReads.selection && doc.textReads == originalReads.text)
        doc.secure = !releases
        let observation = doc.observation
        switch (releases, observation) {
        case (true, .normal(.absent, .value)), (false, .protected(.absent)): break
        default: throw CoreRig.Failure.unexpectedCommand
        }
        guard case .perform(.send(let retry)) = rig.step(.host(observe, .observed(observation))),
              case .key = retry.kind, rig.core.beginRequest(retry) else { throw CoreRig.Failure.invalidRequest }
        #expect(rig.requests.first?.token == retry.token && rig.requests.first?.id != retry.id)
        #expect(retry.context.text == .protected && retry.precedingLength == nil)
        let response = rig.accept(scriptedReply("う", live: live), for: retry,
                                  protection: doc.secure ? .protected : .normal)
        let answer = try rig.drive(response, reply: nil, then: nil)
        #expect(answer == .consumed)
        #expect(rig.requests.map(\.context.text) == [.protected, .protected])
        #expect(rig.requests.allSatisfy { $0.context.settings.liveConversion == live && $0.precedingLength == nil })
        #expect(rig.log.filter { $0 == .mark || $0 == .commit || $0 == .delegate } == [.mark])
        #expect(doc.text == "前あいう後" && doc.mark == 3..<4 && doc.selection == 4..<4)
        #expect(doc.textReads == originalReads.text)
        if !releases { #expect(doc.selectedRangeReads == originalReads.selection) }
    }

    private func finishProtectedReplayMark(in rig: CoreRig) throws -> Token {
        let doc = rig.document
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)),
              case .perform(.send(let request)) = rig.step(.host(token, .observed(doc.observation))),
              case .key = request.kind, rig.core.beginRequest(request) else { throw CoreRig.Failure.invalidRequest }
        try #require(request.context.text == .protected)
        let result = rig.accept(failed, for: request, protection: .protected)
        guard case .perform(.recover(let owner, let query)) = rig.step(result),
              case .perform(.write(let plan)) = rig.step(.host(owner, .recovered(rig.resolve(query)))) else {
            throw CoreRig.Failure.unexpectedCommand
        }
        // The place of a mark made under protection was never proven (#401).
        try #require(plan.target == .implicitMark(length: 2) && plan.protection == .protected)
        // Use the same protected destination proof and controlled document
        // write as CoreRig, without changing the process's actual protection.
        let host = HostAdapter(capabilities: rig.core.capabilities) { doc.secure }
        let destination = host.recoveryDestination(plan, client: DocumentClient(doc)) {
            rig.core.isCurrent(plan.token) && doc.secure
        }
        guard case .some(.protected) = destination, case .commit("あい") = plan.action,
              case .issued(let permit) = rig.core.issuePermit(plan) else { throw CoreRig.Failure.unauthorizedWrite }
        try doc.write(permit)
        try #require(doc.secure && EditProof.noMark(doc.underline))
        var next = rig.step(.wrote(plan, .confirmed))
        if case .perform(.present(let token, .hideCandidates)) = next {
            next = rig.step(.host(token, .presented(succeeded: true)))
        }
        guard case .perform(.observe(let retry)) = next else { throw CoreRig.Failure.unexpectedCommand }
        return retry
    }
}

extension InterruptedProtectionTests {
    @Test(arguments: [false, true])
    func protectionStartsInsideTheActualCaretRead(live: Bool) throws {
        let doc = FakeDocument("前後段")
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("きょうは", live: live))
        rig.clearLog()
        let before = (doc.selectedRangeReads, doc.textReads)
        doc.onSelectedRangeRead = { [unowned doc] in
            doc.onSelectedRangeRead = nil
            doc.secure = true
        }
        rig.duringSend = { _ in
            try #require(doc.secure)
            doc.mark = nil
            doc.selection = 5..<7
        }
        #expect(try rig.key(.character, failed, character: "i") == .consumed)
        #expect(rig.requests.map(\.context.text) == [.protected])
        #expect(doc.selectedRangeReads == before.0 + 1 && doc.textReads == before.1)
        #expect(doc.text == "前きょうは後段" && doc.mark == nil && doc.selection == 5..<7)
        #expect(rig.writes.isEmpty)
    }

    @Test(arguments: [false, true])
    func clearingProtectionInsideTheRestoredWriteCannotExposeTheRetry(live: Bool) throws {
        let doc = FakeDocument()
        doc.secure = true
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("あい", live: live))
        rig.clearLog()
        // This differs from release after confirmation above. The host
        // has applied the write, but its target is no longer confirmed.
        rig.afterWrite = { _ in doc.secure = false }
        rig.duringSend = { $0.converter.replyIfKeySent = scriptedReply("う", live: live) }
        let answer = try rig.key(.character, failed, character: "u")
        #expect(!doc.secure && doc.textReads == 0)
        #expect(answer == .consumed)
        #expect(rig.requests.map(\.context.text) == [.protected])
        #expect(doc.text == "前あい後")
        #expect(doc.mark == nil)
    }
}
