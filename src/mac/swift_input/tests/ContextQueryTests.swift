// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// What is asked of the field for the context a key is sent with, and what
// stops the key when the field or its selection changes meanwhile.
@MainActor
struct ContextQueryTests {
    let settings = InputSettings(mode: .hiragana, liveConversion: false,
                                 correctionContext: true, yenAsBackslash: false)

    @Test func restrictedClientsNeverReceiveProhibitedQueries() throws {
        let client = ProofClient()
        for bundle in ["com.microsoft.Word", "com.microsoft.Excel", "com.microsoft.Powerpoint"] {
            client.bundle = bundle
            let host = try client.preparedHost()
            let prepared = client.bundleReads
            _ = host.observe(client) { true }
            _ = host.context(client, settings: settings) { true }
            #expect(client.bundleReads == prepared)
        }
        #expect(client.selectionReads == 0)
        client.bundle = "com.evernote.Evernote"
        let host = try client.preparedHost()
        _ = host.context(client, settings: settings) { true }
        #expect(client.reads.isEmpty)
    }

    // #226, 6729. Web fields may return zero for the length of a nonempty
    // document. Never substitute the selected text for the preceding text.
    @Test func contextUsesTheStartOfTheSelectionEvenWhenLengthIsZero() throws {
        let client = ProofClient()
        client.reportedLength = 0
        client.document = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"
        let host = try client.preparedHost()
        struct Row { let start: Int, length: Int, expected: String?, reads: Int }
        let rows = [
            Row(start: 30, length: 0, expected: "6789ABCDEFGHIJKLMNOPQRST", reads: 1),
            Row(start: 5, length: 0, expected: "01234", reads: 1),
            Row(start: 3, length: 5, expected: "012", reads: 1),
            Row(start: 0, length: 0, expected: "", reads: 0),
            Row(start: NSNotFound, length: NSNotFound, expected: nil, reads: 0),
            Row(start: 40, length: 0, expected: nil, reads: 1)
        ]
        for row in rows {
            let (start, expected) = (row.start, row.expected)
            client.selection = NSRange(location: start, length: row.length)
            client.reads.removeAll()
            let answer = host.context(client, settings: settings, correctionLength: 24) { true }
            let prefix = expected.map { String($0.suffix(20)) }
            #expect(answer?.text == .normal(preceding: prefix, correctionPreceding: expected), "start=\(start)")
            #expect(client.reads.count == row.reads, "start=\(start)")
        }
    }

    @Test func onePrefixReadServesBothConsumersWithoutSplittingASurrogate() {
        let prefix = "あ😀" + String(repeating: "い", count: 19)
        let plain = EditProof.contextText(prefix, ordinaryLimit: 20, correctionLength: 20)
        #expect(plain == .normal(preceding: String(repeating: "い", count: 19),
                                 correctionPreceding: String(prefix.dropFirst())))
        #expect(EditProof.contextText("", ordinaryLimit: 20, correctionLength: 2) ==
                .normal(preceding: "", correctionPreceding: ""))
        #expect(EditProof.contextText(nil, ordinaryLimit: 20, correctionLength: 2) ==
                .normal(preceding: nil, correctionPreceding: nil))
    }

    @Test func lossOfOwnershipStopsTheRetryAndDiscardsText() throws {
        let client = ProofClient()
        let host = try client.preparedHost()
        client.document = String(repeating: "あ", count: 300)
        client.selection = NSRange(location: 300, length: 0)
        client.limit = 100
        let context = host.context(client, settings: settings, correctionLength: 128) { true }
        #expect(client.reads.map(\.length) == [257, 100])
        #expect(context?.text == .normal(preceding: String(repeating: "あ", count: 20),
                                         correctionPreceding: String(repeating: "あ", count: 100)))
        client.reads.removeAll()
        var active = true
        client.onRead = { active = false }
        let lost = host.context(client, settings: settings, correctionLength: 128) { active }
        #expect(lost == nil)
        #expect(client.reads.map(\.length) == [257])
        client.reads.removeAll()
        active = true
        client.onSelection = { active = false }
        #expect(host.context(client, settings: settings) { active } == nil)
        #expect(client.reads.isEmpty)
        active = true
        client.onLength = { active = false }
        #expect(host.documentLength(client) { active } == .forbidden)
    }

    // KeyReadsTheTextOnceForMozcAndZenz, KeyWithoutZenzReadsForMozcOnly and
    // KeyWhoseZenzRequestFailsReadsForMozcOnly, without an interruption. One
    // read serves both the converter and the correction.
    enum Probe: CaseIterable { case answered, notUsed, failed }

    @Test(arguments: [false, true], Probe.allCases)
    func keyContextFollowsTheProbe(live: Bool, probe: Probe) throws {
        for short in [false, true] {
            try checkProbe(live, probe, short: short)
        }
    }

    private func checkProbe(_ live: Bool, _ probe: Probe, short: Bool) throws {
        let rig = try CoreRig(live: live, probe: probe != .notUsed)
        let client = ProofClient()
        let field = ProofHost(rig, client)
        let text = short ? "前の文" : "abcdefghijklmnopqrstuvwxyz0123"
        if short { client.reportedLength = 0 }
        client.document = text
        client.selection = NSRange(location: text.utf16.count, length: 0)
        let tested = scriptedReply(consumed: false, sent: probe == .answered, precedingLength: 24)
        let replies = (probe == .notUsed ? [] : [tested]) + [scriptedReply("あ")]
        #expect(try field.run(.key(rig.owner, short ? .tab : .character), replies) == .consumed)
        #expect(rig.log == (probe == .notUsed ? [.key] : [.testKey, .key]))
        if probe != .notUsed { #expect(rig.requests.first?.precedingLength == nil) }
        let request = try #require(rig.requests.last)
        #expect((request.precedingLength ?? 0) == (probe == .answered ? 24 : 0))
        #expect(client.reads.count == 1)
        let correction = probe == .answered ? String(text.suffix(24)) : nil
        #expect(request.context.text == .normal(preceding: String(text.suffix(20)), correctionPreceding: correction))
    }

    enum ReadPoint: CaseIterable { case length, selection, firstRead, shorterRead }

    @Test(arguments: [false, true], ReadPoint.allCases)
    func changingTheTargetDuringContextQueriesCancelsTheUnsentKey(live: Bool, point: ReadPoint) throws {
        for changeField in [false, true] {
            let rig = try CoreRig(live: live, probe: true)
            let client = ProofClient()
            let field = ProofHost(rig, client)
            client.document = String(repeating: "あ", count: 300)
            client.selection = NSRange(location: 300, length: 0)
            client.limit = 100
            interrupt(field, at: point) {
                if changeField { try rig.activate(FakeDocument("別欄")) } else { try rig.notify(.click(rig.owner)) }
            }
            let answer = try field.run(.key(rig.owner, .character),
                                       [scriptedReply(consumed: false, precedingLength: 128), scriptedReply("あ")],
                                       expecting: point == .length ? .init(unused: 2)
                                           : .init(cancelled: true, unused: 1))
            #expect(answer == (changeField ? .consumed : .passThrough))
            // The new field starts with a converter of its own, reset.
            let sent: [CoreRig.Action] = (point == .length ? [] : [.testKey]) + (changeField ? [.reset] : [])
            #expect(rig.log.filter { [.testKey, .key, .reset].contains($0) } == sent)
            let expectedReads = point == .shorterRead ? [257, 100] : (point == .firstRead ? [257] : [])
            #expect(client.reads.map(\.length) == expectedReads)
            #expect(client.writes == 0)
            #expect(rig.writes.isEmpty)
            #expect(rig.session.reading.isEmpty)
            #expect(rig.session.commits == 0)
        }
    }

    // Runs `change` once inside the query: the length when the field is
    // observed, the others when the key's context is read, after its probe.
    private func interrupt(_ field: ProofHost, at point: ReadPoint, _ change: @escaping () throws -> Void) {
        let client = field.client
        let run: () -> Void = { do { try change() } catch { Issue.record(error) } }
        switch point {
        case .length: client.onLength = run
        case .selection: field.rig.duringSend = { [unowned client] _ in client.onSelection = run }
        case .firstRead, .shorterRead:
            client.onRead = { [unowned client] in
                if client.reads.count == (point == .firstRead ? 1 : 2) { run() }
            }
        }
    }
}

extension ContextQueryTests {
    @Test(arguments: [false, true])
    func aNewEditDuringTheContextReadStopsTheOriginalKey(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        // Arm the interruption on the outer request, then run the
        // nested key inside the actual read, before its answer is used.
        var entered = false
        rig.beforeSend = { [unowned doc] driver in
            doc.onTextRead = { [unowned driver, unowned doc] in
                doc.onTextRead = nil
                entered = true
                do { try driver.key(.character, scriptedReply("新", live: live)) } catch { Issue.record(error) }
            }
        }
        let answer = try rig.drive(.key(rig.owner, .character), reply: nil, then: nil, literal: "a")
        try #require(entered && doc.text == "前新後" && doc.mark == 1..<2)
        #expect(answer == .consumed)
        if answer == .passThrough { try doc.delegated(.character, character: "a") }
        #expect(doc.text == "前新後")
        #expect(doc.mark == 1..<2)
        #expect(rig.log.filter { $0 == .key }.count == 1)
        #expect(rig.writes.count == 1)
    }

    @Test func eachContextUsesTheCurrentProtectionOfTheSameField() throws {
        var protected = false
        let host = HostAdapter(capabilities: [.selectedRange, .surroundingText]) { protected }
        let doc = FakeDocument()
        let client = DocumentClient(doc)
        for secure in [false, true, false] {
            protected = secure
            let reads = (doc.selectedRangeReads, doc.textReads)
            let context = try #require(host.context(client, settings: settings, correctionLength: 0) { true })
            if secure {
                #expect(context.text == .protected)
                #expect(doc.selectedRangeReads == reads.0 && doc.textReads == reads.1)
            } else {
                #expect(context.text == .normal(preceding: "前", correctionPreceding: nil))
            }
        }
    }
}

extension ContextQueryTests {
    enum AfterKey: CaseIterable { case same, different, differentWithMark, returned }

    // The second key commits without a mark. Only the original field can
    // receive the first key, and only if the user never left it.
    @Test(arguments: [false, true], AfterKey.allCases)
    func anOvertakenKeyCannotFollowTheUser(live: Bool, after: AfterKey) throws {
        let rig = try CoreRig(live: live, probe: true)
        let first = rig.document
        let other = FakeDocument("別欄")
        rig.beforeSend = { driver in
            try driver.key(.character, scriptedReply(commit: "新", live: live))
            if after == .same { return }
            try driver.activate(other, deactivateFirst: after == .returned)
            if after == .differentWithMark { try driver.key(.character, scriptedReply("別", live: live)) }
            if after == .returned { try driver.activate(first) }
        }
        let answer = try rig.drive(.key(rig.owner, .character), reply: nil, then: nil)
        #expect(answer == (after == .same ? .passThrough : .consumed))
        #expect(first.text == "前新後" && first.mark == nil)
        #expect(other.text == (after == .differentWithMark ? "別別欄" : "別欄"))
        #expect(other.mark == (after == .differentWithMark ? 1..<2 : nil))
    }

    @Test(arguments: [false, true], [false, true])
    func anOvertakenTabRespectsTheNewMarksProtection(live: Bool, secure: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.duringObservation = { driver in
            driver.document.secure = secure
            try driver.key(.character, scriptedReply("新", live: live))
        }
        let answer = try rig.drive(.key(rig.owner, .tab), reply: nil, then: nil)
        #expect(answer == (secure ? .passThrough : .consumed))
        #expect(rig.document.markedText == "新" && rig.document.protectedReads == 0)
    }

    // The unsent Tab was protected. The field can now type it over the
    // unprotected mark created by the next key.
    @Test(arguments: [false, true])
    func aProtectedTabCannotReplaceANewUnprotectedMark(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        doc.secure = true
        let reads = doc.selectedRangeReads
        rig.beforeSend = { driver in
            try #require(driver.core.facts.privacy == .protected)
            #expect(doc.selectedRangeReads == reads && doc.protectedReads == 0)
            doc.secure = false
            try driver.key(.character, scriptedReply("新", live: live))
        }
        let answer = try rig.drive(.key(rig.owner, .tab), reply: nil, then: nil)
        try #require(rig.core.phase.mark?.metProtection == false && doc.markedText == "新")
        #expect(rig.requests.count == 1 && doc.protectedReads == 0)
        #expect(answer == .consumed)
        if answer == .passThrough { try doc.replace("\t") }
        #expect(doc.text == "前新後" && doc.mark == 1..<2 && doc.selection == 2..<2)
    }
}
