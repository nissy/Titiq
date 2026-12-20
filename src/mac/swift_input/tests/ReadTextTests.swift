// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// HostAdapter.readText: what a field's answer for a range proves about its
// text, and when the range may be read again in pieces (#282, #360).
@MainActor
struct ReadTextTests {
    // #282: the range the application names for its text. A missing answer
    // falls back to the length; another range is never the requested text,
    // even when the text itself matches, nor in one piece of a split read.
    @Test func aReadNamingAnotherRangeIsContradicted() throws {
        let client = ProofClient()
        client.document = "前にほん後"
        let span = try #require(DocumentRange(location: 1, length: 3))
        #expect(HostAdapter.readText(client, range: span) { true } == .text("にほん"))
        client.answeredRange = { _ in nil }
        #expect(HostAdapter.readText(client, range: span) { true } == .text("にほん"))
        client.answeredRange = { NSRange(location: $0.location + 1, length: $0.length) }
        #expect(HostAdapter.readText(client, range: span) { true } == .contradicted)
        client.answeredRange = { $0.length == 1 ? NSRange(location: 0, length: 1) : $0 }
        client.limit = 2
        client.reads = []
        #expect(HostAdapter.readText(client, range: span, text: "にほん", knownLength: 2) { true }
                == .contradicted)
        #expect(client.reads.map(\.length) == [3, 2, 1])
        // Text of another length than the range it is answered for, even
        // the exact one.
        client.limit = Int.max
        client.answeredRange = { $0 }
        client.answeredText = "にほ"
        #expect(HostAdapter.readText(client, range: span) { true } == .contradicted)
        client.answeredRange = { NSRange(location: $0.location, length: 2) }
        client.answeredText = "に"
        #expect(HostAdapter.readText(client, range: span) { true } == .contradicted)
        client.answeredText = nil
        // A contradiction outlasts a field that cannot be read just after.
        client.limit = Int.max
        client.answeredRange = { NSRange(location: $0.location + 1, length: $0.length) }
        var calls = 0
        #expect(HostAdapter.readText(client, range: span) { calls += 1; return calls == 1 } == .contradicted)
    }

    // An application that shortens a read at a limit answers for the part
    // it returns: not a contradiction, and the split read still serves.
    @Test func aShortenedReadFallsBackToTheSplitRead() throws {
        let client = ProofClient()
        client.document = "前にほん後"
        client.answeredRange = { NSRange(location: $0.location, length: min($0.length, 2)) }
        let span = try #require(DocumentRange(location: 1, length: 3))
        #expect(HostAdapter.readText(client, range: span) { true } == .unreadable)
        client.reads = []
        #expect(HostAdapter.readText(client, range: span, text: "にほん", knownLength: 2) { true }
                == .text("にほん"))
        #expect(client.reads.map(\.length) == [3, 2, 1])
    }

    // #360: a text shorter than the range, from a field that does not name
    // the range it answered for, is not read again in pieces.
    @Test func aShorterUnnamedAnswerIsNotReadInPieces() throws {
        let client = ProofClient()
        client.document = "前にほん後"
        client.answeredRange = { _ in nil }
        client.answeredText = "にほ"
        let span = try #require(DocumentRange(location: 1, length: 3))
        #expect(HostAdapter.readText(client, range: span, text: "にほん", knownLength: 2) { true } == .unreadable)
        #expect(client.reads.map(\.length) == [3])
    }

    // #360: a field that changes while one piece is read, the first or the
    // last, gives no text.
    @Test(arguments: [2, 3])
    func aFieldThatChangesDuringAPieceIsUnreadable(changed: Int) throws {
        let client = ProofClient()
        client.document = "前にほん後"
        client.limit = 2
        let span = try #require(DocumentRange(location: 1, length: 3))
        let read = HostAdapter.readText(client, range: span, text: "にほん", knownLength: 2) {
            client.reads.count < changed
        }
        #expect(read == .unreadable)
        #expect(client.reads.count == changed)
    }
}
