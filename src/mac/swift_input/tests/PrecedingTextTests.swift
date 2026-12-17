// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
import TitiqReplyFixture
@testable import TitiqInput

// The old controller's ReconvertSendsTheTextBeforeTheSelection and the tests
// after it. The receiver reads the text before a selection by the rules for
// the text before a caret, and gives up a reconversion when the selection,
// the field or the protection changes while it reads.
@MainActor
struct PrecedingTextTests {
    private func rig(_ text: String, _ selection: Range<Int>, live: Bool,
                     correction: UInt32 = 0) throws -> CoreRig {
        let rig = try CoreRig(FakeDocument(text, selection: selection), live: live, probe: correction > 0)
        rig.viaHost = true
        rig.reconversionLength = correction
        rig.clearLog()
        return rig
    }

    private func reconversion(_ rig: CoreRig) -> Request? {
        rig.requests.first { if case .reconvert = $0.kind { true } else { false } }
    }

    // ReconvertSendsTheTextBeforeTheSelection
    @Test(arguments: [false, true])
    func reconversionSendsTheTextBeforeTheSelection(live: Bool) throws {
        let rig = try rig("前の文あいうえお", 3..<8, live: live)
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("あいうえお", live: live))
        let request = try #require(reconversion(rig))
        #expect(request.context.text == .normal(preceding: "前の文", correctionPreceding: nil))
    }

    // ReconvertDistinguishesNoPrecedingTextFromNoAnswer. No text before the
    // selection is sent as empty; an unanswered read sends nothing.
    enum Before: CaseIterable { case none, unanswered, answered }

    @Test(arguments: [false, true], Before.allCases)
    func reconversionDistinguishesNoTextBeforeFromNoAnswer(live: Bool, before: Before) throws {
        let prefix = before == .none ? "" : "ここは前の文"
        let start = prefix.utf16.count
        let rig = try rig(prefix + "あいうえお", start..<(start + 5), live: live, correction: 24)
        // The selection itself stays readable.
        if before == .unanswered { rig.document.readLimit = 5 }
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("あいうえお", live: live))
        let request = try #require(reconversion(rig))
        switch before {
        case .none:
            #expect(request.context.text == .normal(preceding: "", correctionPreceding: ""))
        case .unanswered:
            #expect(request.context.text == .normal(preceding: nil, correctionPreceding: nil))
        case .answered:
            #expect(request.context.text == .normal(preceding: prefix, correctionPreceding: prefix))
        }
        #expect(request.revision == rig.core.revision)
    }

    // ReconvertStopsWhenTheCaretMovesInTheSameField and
    // ReconvertStopsWhenItsSurroundingReadIsInterrupted, while the receiver
    // reads the text before the selection.
    enum Change: CaseIterable { case caretMoves, fieldChanges, protectionStarts }

    @Test(arguments: [false, true], Change.allCases)
    func changeWhileReadingTheTextBeforeStopsTheReconversion(live: Bool, change: Change) throws {
        let rig = try rig("前の文あ", 3..<4, live: live)
        let doc = rig.document
        let other = FakeDocument("別の欄")
        var changes = 0
        // The selection is read first; the next read is the text before it.
        rig.duringSelectionRead = { rig in
            doc.onTextRead = {
                doc.onTextRead = nil
                changes += 1
                switch change {
                case .caretMoves: doc.selection = 1..<1
                case .fieldChanges: do { try rig.activate(other) } catch { Issue.record(error) }
                case .protectionStarts: doc.secure = true
                }
            }
        }
        try rig.notify(.reedit(rig.owner))
        doc.onTextRead = nil
        #expect(changes == 1)
        #expect(reconversion(rig) == nil && !rig.log.contains(.reconvert))
        #expect(rig.writes.isEmpty && doc.text == "前の文あ" && doc.mark == nil)
        #expect(other.text == "別の欄" && other.mark == nil)
    }
}

// The old controller's PrecedingContextFollowsTheApplicationAnswer and the
// tests after it, at the host. An exception from a long read counts as a
// rejection: the shorter read follows unless the field or protection changed.
extension PrecedingTextTests {
    private var settings: InputSettings {
        InputSettings(mode: .hiragana, liveConversion: false, correctionContext: true, yenAsBackslash: false)
    }

    private func host(_ secure: @escaping () -> Bool = { false }) -> HostAdapter {
        HostAdapter(capabilities: [.selectedRange, .surroundingText], secureInput: secure)
    }

    private func lengths(_ client: TitiqRaisingTextClient) -> [Int] { client.reads.map(\.rangeValue.length) }

    enum During: CaseIterable { case nothing, fieldChanges, protectionStarts }

    @Test(arguments: During.allCases)
    func raisingLongReadIsRetriedShorter(during: During) {
        let client = TitiqRaisingTextClient()
        client.document = String(repeating: "あ", count: 300)
        client.selection = NSRange(location: 300, length: 0)
        client.limit = 100
        var active = true
        var secure = false
        client.onRead = {
            client.onRead = nil
            switch during {
            case .nothing: break
            case .fieldChanges: active = false
            case .protectionStarts: secure = true
            }
        }
        let context = host { secure }.context(client, settings: settings, correctionLength: 128) { active }
        switch during {
        case .nothing:
            #expect(lengths(client) == [257, 100])
            #expect(context?.text == .normal(preceding: String(repeating: "あ", count: 20),
                                             correctionPreceding: String(repeating: "あ", count: 100)))
        case .fieldChanges:
            #expect(lengths(client) == [257] && context == nil)
        case .protectionStarts:
            #expect(lengths(client) == [257] && context?.text == .protected)
        }
        #expect(client.lengthReads == 0)
    }

    // PrecedingContextRejectsAnInactiveFieldBeforeReading
    @Test func inactiveFieldIsNotRead() {
        let client = TitiqRaisingTextClient()
        client.document = "前の文"
        client.selection = NSRange(location: 3, length: 0)
        #expect(host().context(client, settings: settings, correctionLength: 24) { false } == nil)
        #expect(client.selectionReads == 0 && client.reads.isEmpty && client.lengthReads == 0)
    }

    // PrecedingContextDropsAHalfCharacterAtTheStart. The read starts inside
    // the emoji; its low surrogate is dropped before the text reaches Swift.
    @Test func readStartingInsideACharacterDropsItsHalf() throws {
        let client = TitiqRaisingTextClient()
        let rest = String(repeating: "B", count: 19)
        client.document = "A😀" + rest
        client.selection = NSRange(location: 22, length: 0)
        try #require(CFStringIsSurrogateLowCharacter((client.document as NSString).character(at: 2)))
        let context = host().context(client, settings: settings, correctionLength: 0) { true }
        #expect(client.reads.map(\.rangeValue) == [NSRange(location: 2, length: 20)])
        #expect(context?.text == .normal(preceding: rest, correctionPreceding: nil))
    }
}
