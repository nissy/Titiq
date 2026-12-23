// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// HostAdapter.readText and the checks on it: what a field's answer for a range
// proves about its text, and when the range may be read again in pieces
// (#282, #360).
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

    // #435: an answer without text names no other text, whatever range
    // comes with it. Chrome gives nil and {0, 0} for a mark it shows.
    @Test func aReadWithoutTextIsUnreadableNotContradicted() throws {
        let client = ProofClient()
        client.document = "前にほん後"
        client.withholds = { _ in true }
        let span = try #require(DocumentRange(location: 1, length: 3))
        #expect(HostAdapter.readText(client, range: span) { true } == .unreadable)
        #expect(HostAdapter.readText(client, range: span, text: "にほん", knownLength: 2) { true }
                == .unreadable)
    }

    // #435: a mark whose text the field withholds is accepted by its exact
    // place only for the write that just made it, never for a later proof.
    @Test func aWithheldMarkIsAcceptedOnlyWhereItWasJustWritten() throws {
        let client = ProofClient()
        client.document = "前日本後"
        client.mark = NSRange(location: 1, length: 2)
        client.selection = NSRange(location: 3, length: 0)
        client.withholds = { _ in true }
        let host = try client.preparedHost()
        let span = AnchoredSpan(range: try #require(DocumentRange(location: 1, length: 2)), text: "日本")
        #expect(host.checkAnchoredMark(client, span) { true } == .unavailable)
        #expect(host.checkAnchoredMark(client, span, withheld: .acceptsWrittenPlace) { true } == .current)
        // Elsewhere, or with text named for another range, it is not.
        client.mark = NSRange(location: 2, length: 2)
        #expect(host.checkAnchoredMark(client, span, withheld: .acceptsWrittenPlace) { true } != .current)
        client.mark = NSRange(location: 1, length: 2)
        client.withholds = nil
        client.answeredRange = { NSRange(location: $0.location + 1, length: $0.length) }
        #expect(host.checkAnchoredMark(client, span, withheld: .acceptsWrittenPlace) { true } != .current)
        // A caret or a mark that moves during the read leaves nothing proven.
        client.answeredRange = nil
        client.withholds = { _ in true }
        client.onRead = { [weak client] in client?.selection = NSRange(location: 1, length: 0) }
        #expect(host.checkAnchoredMark(client, span, withheld: .acceptsWrittenPlace) { true } != .current)
        client.selection = NSRange(location: 3, length: 0)
        client.onRead = { [weak client] in client?.mark = NSRange(location: 2, length: 2) }
        #expect(host.checkAnchoredMark(client, span, withheld: .acceptsWrittenPlace) { true } != .current)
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

    @Test func longerRestoredReadUsesEarlierReadLimitAndTheOriginalRange() throws {
        let client = ProofClient()
        let host = try client.preparedHost()
        client.document = "前にほん後"
        client.mark = NSRange(location: 4, length: 3)
        client.selection = NSRange(location: 1, length: 3)
        client.limit = 2
        let span = try #require(DocumentRange(location: 1, length: 3))
        let valid = host.verify(client, .init(range: span, text: "にほん", knownLength: 2), protection: .normal) { true }
        #expect(valid == .current)
        #expect(client.reads.map(\.length) == [3, 2, 1])
        #expect(client.reads.map(\.location) == [1, 1, 3])
        client.onRead = { [weak client] in client?.selection = NSRange(location: 5, length: 0) }
        let changed = host.verify(client, .init(range: span, text: "にほん", knownLength: 2), protection: .normal) { true }
        #expect(changed == .unavailable)
    }

    // A piece of the restored read never ends between the halves of a
    // surrogate pair: it stops before the lead and the next one starts there.
    @Test func restoredReadKeepsASurrogatePairInOnePiece() throws {
        let client = ProofClient()
        let host = try client.preparedHost()
        client.document = "前あ😀後"
        client.mark = NSRange(location: 4, length: 3)
        client.selection = NSRange(location: 1, length: 3)
        client.limit = 2
        let span = try #require(DocumentRange(location: 1, length: 3))
        let valid = host.verify(client, .init(range: span, text: "あ😀", knownLength: 2), protection: .normal) { true }
        #expect(valid == .current)
        #expect(client.reads.map(\.length) == [3, 1, 2])
        #expect(client.reads.map(\.location) == [1, 1, 2])
    }

    @Test func adjacentMatchingWordCannotProveTheOriginalMark() throws {
        let client = ProofClient()
        let host = try client.preparedHost()
        let original = try #require(DocumentRange(location: 1, length: 2))
        client.document = "前東京日本"
        client.mark = NSRange(location: 3, length: 2)
        let valid = host.verify(client, .init(range: original, text: "日本"), protection: .normal) { true }
        #expect(valid == .changed)
        #expect(client.reads == [NSRange(location: 1, length: 2)])
    }

    @Test func anAnchoredEditRejectsUnreadableOrChangedText() throws {
        let client = ProofClient()
        let host = try client.preparedHost()
        client.limit = 0
        client.mark = NSRange(location: 1, length: 2)
        let span = try #require(DocumentRange(location: 1, length: 2))
        let resuming = host.verify(client, .init(range: span, text: "日本"), protection: .normal) { true }
        #expect(resuming == .unavailable)
        #expect(client.reads.count == 1)
        client.limit = 2
        client.document = "前東京後"
        let changed = host.verify(client, .init(range: span, text: "日本"), protection: .normal) { true }
        #expect(changed == .changed)
    }

    @Test func selectionMovementDuringReadInvalidatesReconversion() throws {
        let client = ProofClient()
        let host = try client.preparedHost()
        client.selection = NSRange(location: 1, length: 2)
        client.onRead = { [weak client] in client?.selection = NSRange(location: 3, length: 0) }
        let read = host.selection(client, protection: .normal) { true }
        #expect(read == .unavailable)
        #expect(client.reads.count == 1)
    }
}
