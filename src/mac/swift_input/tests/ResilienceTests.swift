// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

@MainActor
struct ResilienceTests {
    @Test func oldResponseCannotWriteAfterChangingFields() throws {
        let first = FakeDocument()
        let second = FakeDocument("別欄")
        let rig = try CoreRig(first)
        let old = rig.owner
        rig.duringSend = { driver in
            driver.document = second
            driver.owner = Owner(controller: old.controller, field: FieldID(2), activation: ActivationID(2))
            try driver.notify(.activate(driver.owner, live: driver.liveFields))
        }
        let answer = try rig.key(.character, scriptedReply("あ"))
        #expect(answer == .consumed)
        #expect(rig.writes.isEmpty)
        #expect(first.text == "前後")
        #expect(second.text == "別欄")
        try rig.key(.character, scriptedReply("い"))
        #expect(second.text == "別い欄")
        #expect(first.text == "前後")
    }

    @Test func unrelatedOrRepeatedCompletionsCannotAdvanceAnOperation() throws {
        let rig = try CoreRig()
        rig.duringSend = { driver in
            let request = try #require(driver.requests.last)
            #expect(!driver.core.beginRequest(request))
            let token = request.token
            guard case .idle = driver.step(.completed(token, .server(RequestID(0), .replied(scriptedReply("別"))))),
                  case .idle = driver.step(.host(token, .presented(succeeded: true))),
                  case .idle = driver.step(.host(token, .observed(driver.document.observation)))
            else { Issue.record("Foreign completion advanced the call"); return }
        }
        rig.afterWrite = { driver in
            let plan = try #require(driver.writes.last)
            if case .issued = driver.core.issuePermit(plan) {
                Issue.record("Issued a second permit for the same write")
            }
        }
        try rig.key(.character, scriptedReply("あ"))
        let request = try #require(rig.requests.first)
        let plan = try #require(rig.writes.first)
        guard case .idle = rig.step(.completed(request.token, .server(request.id, .replied(scriptedReply("別"))))),
              case .idle = rig.step(.wrote(plan, .confirmed))
        else { Issue.record("Repeated completion advanced the call"); return }
        #expect(rig.document.text == "前あ後")
        #expect(rig.writes.count == 1)
    }

    // The session has accepted Return. A synchronous activation runs before
    // Core sees the response, while the application still has the old mark.
    @Test(arguments: [false, true])
    func reactivatingBeforeDeliveryPreservesTheAcceptedCommit(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("日本"))
        rig.clearLog()
        var observed = false
        rig.duringSend = { driver in
            try #require(driver.session.commits == 1)
            try #require(driver.session.reading.isEmpty)
            try #require(driver.document.markedText == "日本")
            observed = true
            try driver.activate(driver.document)
        }
        let answer = try rig.press(.enter)
        #expect(observed)
        #expect(answer == .consumed)
        #expect(rig.log.filter { $0 == .key || $0 == .commit } == [.key, .commit])
        #expect(rig.document.text == "前日本後")
        #expect(rig.document.mark == nil)
        #expect(rig.document.selection == 3..<3)
        try rig.press(.text("い"))
        #expect(rig.document.text == "前日本い後")
        #expect(rig.document.mark == 3..<4)
        try rig.press(.enter)
        #expect(rig.session.commits == 2)
        #expect(rig.document.text == "前日本い後")
        #expect(rig.document.mark == nil)
    }
}
