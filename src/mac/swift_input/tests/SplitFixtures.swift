// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// A split reply over a shown mark. mozc_imk_input_controller_test.mm injects
// the same interruptions through MockClient: keep both suites' callback timing
// and next-key checks in sync.
@MainActor
protocol SplitFixture {}

extension SplitFixture {
    func start(_ live: Bool, text: String = "この箸", secure: Bool = false,
               replyLive: Bool? = nil) throws -> CoreRig {
        let doc = FakeDocument()
        doc.secure = secure
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply(text, live: replyLive))
        try #require(doc.mark == 1..<(1 + text.utf16.count))
        rig.clearLog()
        return rig
    }

    func split(_ rig: CoreRig, live: Bool? = nil, commits: Int = 1) throws {
        let reply = scriptedReply("箸", commit: "この",
                                  candidates: samplePage(.conversion, ["箸"], focus: 0), live: live)
        let outcome = try rig.key(.character, reply)
        #expect(outcome == .consumed)
        #expect(rig.log.filter { $0 == .commit }.count == commits)
    }
}

// A split whose rest could not be placed yet.
@MainActor
protocol RemainderFixture: SplitFixture {}

extension RemainderFixture {
    func unplaced(_ live: Bool) throws -> CoreRig {
        let rig = try start(live, replyLive: live)
        rig.afterWrite = { $0.document.reportedSelection = .unavailable }
        try rig.key(.other, scriptedReply("箸", commit: "この", live: live))
        try #require(rig.document.text == "前この後" && rig.document.mark == nil)
        rig.clearLog()
        return rig
    }

    func pending(_ rig: CoreRig) -> String? {
        guard case .remainder(let rest?, _) = rig.core.phase else { return nil }
        return rest.text
    }

    func mark(_ location: Int, _ length: Int) throws -> ObservedRange {
        .value(try #require(DocumentRange(location: location, length: length)))
    }
}

// webkit: Safari answers the document length 0 while a mark is set, and
// clips reads at the end (#211, VM trace of 2026-12-18).
enum CombinedField: CaseIterable { case ordinary, office, secure, evernote, webkit }

enum CombinedOperation: CaseIterable {
    case typing, clause

    var suffix: String { self == .typing ? "い" : "いい天気" }
    var converted: String { self == .typing ? "今日は" : "今日はいい天気" }
}

// A converted phrase in each kind of field, and the reply that splits it.
@MainActor
protocol CombinedCommitFixture {}

extension CombinedCommitFixture {
    typealias Field = CombinedField
    typealias Operation = CombinedOperation

    func converted(_ operation: Operation, in field: Field, live: Bool,
                   text: String = "前後") throws -> CoreRig {
        let doc = FakeDocument(text)
        switch field {
        case .ordinary: break
        case .office: doc.capabilities.remove(.selectedRange)
        case .secure: doc.secure = true
        case .evernote: doc.capabilities.remove(.surroundingText)
        case .webkit: doc.reportedLength = 0; doc.clipsReads = true
        }
        doc.capabilities = try #require(HostAdapter.capabilities(DocumentClient(doc)))
        let rig = try CoreRig(doc, live: live)
        let keys = operation == .typing ? "kyouha" : "kyouhaiitenki"
        let readings = ["k", "ky", "きょ", "きょう", "きょうh", "きょうは",
                        "きょうはい", "きょうはいい", "きょうはいいt", "きょうはいいて",
                        "きょうはいいてn", "きょうはいいてんk", "きょうはいいてんき"]
        for (key, reading) in zip(keys, readings) {
            try rig.key(.character, scriptedReply(reading, live: live), character: String(key))
        }
        try rig.key(.space, scriptedReply(operation.converted, live: live))
        try #require(doc.markedText == operation.converted)
        rig.clearLog()
        return rig
    }

    func split(_ rig: CoreRig, _ operation: Operation, commits: Int = 1) throws {
        let typing = operation == .typing
        let reply = scriptedReply(operation.suffix, commit: "今日は", live: rig.session.live,
                                  replayKeyAfterCommit: typing ? true : nil)
        let answer = try rig.key(typing ? .character : .other, reply, character: typing ? "i" : "n")
        #expect(answer == .consumed)
        #expect(rig.log.filter { $0 == .key }.count == 1)
        #expect(rig.log.filter { $0 == .commit }.count == commits)
    }
}
