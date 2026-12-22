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
        let rig = try CoreRig(live: live, probe: probe != .notUsed)
        let client = ProofClient()
        let field = ProofHost(rig, client)
        let text = "abcdefghijklmnopqrstuvwxyz0123"
        client.document = text
        client.selection = NSRange(location: 30, length: 0)
        let tested = scriptedReply(consumed: false, sent: probe == .answered, precedingLength: 24)
        let replies = (probe == .notUsed ? [] : [tested]) + [scriptedReply("あ")]
        #expect(try field.run(.key(rig.owner, .character), replies) == .consumed)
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
