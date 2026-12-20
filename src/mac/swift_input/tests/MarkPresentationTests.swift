// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import AppKit
import Testing
@testable import TitiqInput

// What a reply looks like as the mark in the field: the underline of each
// clause and the selection inside it, as setMarkedText receives them.
@MainActor
struct MarkPresentationTests {
    private func segment(_ value: String, highlighted: Bool = false, key: String? = nil,
                         scalarCount: UInt32? = nil) -> Reply.Segment {
        Reply.Segment(highlighted: highlighted, value: value,
                      scalarCount: scalarCount ?? UInt32(value.unicodeScalars.count),
                      key: key, pendingRoman: nil, correctedReading: nil)
    }

    private func conversion(_ segments: [Reply.Segment], cursor: UInt32, live: Bool) -> Reply {
        return Reply(sent: true, sessionID: 1, error: .success, consumed: true,
                     privateInput: nil, mode: .hiragana, status: nil, result: nil,
                     preedit: .init(cursor: cursor, highlightedPosition: nil, toggleable: nil, segments: segments),
                     deletion: nil, candidates: nil, callback: nil,
                     live: .init(conversion: live, pending: nil, reading: nil,
                                 correctionPending: nil, precedingTextRequestLength: nil),
                     replayKeyAfterCommit: nil)
    }

    private func applyMark(_ reply: Reply, to field: ProofHost,
                           text: String, cursor: Int) throws -> NSAttributedString {
        let (rig, client) = (field.rig, field.client)
        let writes = client.writes
        let result = try field.run(.key(rig.owner, .character), [reply])
        #expect(result == .consumed)
        #expect(client.writes == writes + 1)
        #expect(client.commits == 0)
        let mark = try #require(client.lastMark)
        try #require(mark.string == text)
        #expect(client.lastCursor == NSRange(location: cursor, length: 0))
        return mark
    }

    private func verifyUnderline(_ mark: NSAttributedString, in range: Range<Int>, focused: Bool) {
        var effective = NSRange()
        let attributes = mark.attributes(at: range.lowerBound, effectiveRange: &effective)
        #expect(effective == NSRange(range))
        let known: Set<NSAttributedString.Key> = [.underlineStyle, .underlineColor, .markedClauseSegment]
        #expect(known.isSuperset(of: attributes.keys))
        let expected = focused ? NSUnderlineStyle.thick : NSUnderlineStyle.single
        #expect((attributes[.underlineStyle] as? NSNumber)?.intValue == expected.rawValue)
        let color = focused ? NSColor.textColor : NSColor.tertiaryLabelColor
        #expect((attributes[.underlineColor] as? NSColor) == color)
    }

    // 1c4a350f6 ExplicitConversionPreservesFocusedClauseCursor and
    // LiveConversionUsesUnfocusedTextAndUnspecifiedSelection.
    @Test(arguments: [false, true], [false, true])
    func focusedClauseUsesTheCurrentReplyRatherThanThePreference(live: Bool, afterPreview: Bool) throws {
        let rig = try CoreRig(live: live)
        let client = ProofClient()
        let field = ProofHost(rig, client)
        let clauses = [segment("どういう", highlighted: true), segment("こと")]
        if afterPreview {
            let preview = conversion(clauses, cursor: 4, live: true)
            let mark = try applyMark(preview, to: field, text: "どういうこと", cursor: NSNotFound)
            verifyUnderline(mark, in: 0..<6, focused: false)
            #expect(client.characterAttributeReads == 0)
        }
        let reply = conversion(clauses, cursor: 4, live: false)
        let mark = try applyMark(reply, to: field, text: "どういうこと", cursor: 4)
        verifyUnderline(mark, in: 0..<4, focused: true)
        verifyUnderline(mark, in: 4..<6, focused: false)
        #expect(client.document == "前日本どういうこと後")
        #expect(client.mark == NSRange(location: 3, length: 6))
    }

    // 1c4a350f6 UpdateComposedString. The last segment declares two scalars for "def".
    @Test(arguments: [false, true])
    func emptyThenMixedAnnotationsUseTheDisplayedRanges(_ live: Bool) throws {
        let rig = try CoreRig(live: live)
        let client = ProofClient()
        let field = ProofHost(rig, client)
        let empty = try field.run(.key(rig.owner, .character), [scriptedReply()])
        #expect(empty == .consumed)
        #expect(client.writes == 0)
        #expect(client.mark.location == NSNotFound)
        let reply = conversion([segment("a"), segment("bc", highlighted: true), segment("def", scalarCount: 2)],
                               cursor: 0, live: false)
        let mark = try applyMark(reply, to: field, text: "abcdef", cursor: 0)
        verifyUnderline(mark, in: 0..<1, focused: false)
        verifyUnderline(mark, in: 1..<3, focused: true)
        verifyUnderline(mark, in: 3..<6, focused: false)
    }

    // 1c4a350f6 CompositionConvertsCodePointCursorToUtf16.
    @Test(arguments: [false, true])
    func focusRangeCountsUTF16UnitsAndNoneUsesAThinLine(_ live: Bool) throws {
        let rig = try CoreRig(live: live)
        let client = ProofClient()
        let field = ProofHost(rig, client)
        let emoji = scriptedReply("😀あ", preeditCursor: 1)
        _ = try applyMark(emoji, to: field, text: "😀あ", cursor: 2)
        let reply = conversion([segment("😀"), segment("bc", highlighted: true), segment("def")], cursor: 1, live: false)
        let mark = try applyMark(reply, to: field, text: "😀bcdef", cursor: 2)
        verifyUnderline(mark, in: 0..<2, focused: false)
        verifyUnderline(mark, in: 2..<4, focused: true)
        verifyUnderline(mark, in: 4..<7, focused: false)
    }

    // 1c4a350f6 LiveConversionUsesDisplayedValueWithoutClauseFocus.
    @Test func liveSelectionDoesNotRequireReadingAndDisplayLengthsToAgree() throws {
        let rig = try CoreRig(live: true)
        let client = ProofClient()
        let field = ProofHost(rig, client)
        let reply = conversion([segment("愛", highlighted: true, key: "あい")], cursor: 2, live: true)
        let mark = try applyMark(reply, to: field, text: "愛", cursor: NSNotFound)
        verifyUnderline(mark, in: 0..<1, focused: false)
    }

    // 1c4a350f6 ProcessOutputAppliesLiveConversionPresentation and
    // ExplicitCompositionRestoresSpecifiedSelectionAfterLiveConversion.
    @Test func liveOutputThenCompositionRestoresTheSpecifiedSelection() throws {
        let rig = try CoreRig(live: true)
        let client = ProofClient()
        let field = ProofHost(rig, client)
        let reply = conversion([segment("愛", highlighted: true)], cursor: 1, live: true)
        let mark = try applyMark(reply, to: field, text: "愛", cursor: NSNotFound)
        verifyUnderline(mark, in: 0..<1, focused: false)
        _ = try applyMark(scriptedReply("あ"), to: field, text: "あ", cursor: 1)
    }
}
