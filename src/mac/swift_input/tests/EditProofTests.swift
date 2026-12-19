// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import AppKit
import Testing
@testable import TitiqInput

// Expose just the selectors IMK actually calls. This exercises the SDK
// boundary without registering an IME or reading the user's document.
@MainActor
private final class ProofClient: NSObject {
    var bundle = "test.field"
    private(set) var bundleReads = 0
    var windowReads = 0
    @objc var bundleIdentifier: String {
        bundleReads += 1
        return bundle
    }

    // An unprotected field, never the system's state: results do not depend
    // on the Secure Input of the machine running the tests (#275).
    func preparedHost() throws -> HostAdapter {
        HostAdapter(capabilities: try #require(HostAdapter.capabilities(self))) { false }
    }

    var document = "前日本後"
    var selection = NSRange(location: 3, length: 0)
    var mark = NSRange(location: NSNotFound, length: 0)
    // IMK reports can lag behind the actual document used by an implicit edit.
    var reportedDocument: String?
    var reportedMark: NSRange?
    var lastMark: NSAttributedString?
    var lastCursor: NSRange?
    private(set) var characterAttributeReads = 0
    var commits = 0
    var limit = Int.max
    var selectionReads = 0
    var reads: [NSRange] = []
    var writes = 0
    var onRead: (() -> Void)?
    var onSelection: (() -> Void)?
    var onLength: (() -> Void)?
    var onWrite: (() -> Void)?

    private(set) var supportReads = 0
    @objc func supportsProperty(_ tag: UInt32) -> Bool {
        supportReads += 1
        return true
    }
    @objc func markedRange() -> NSRange { reportedMark ?? mark }
    @objc(attributesForCharacterIndex:lineHeightRectangle:)
    func attributes(_ index: Int32, lineHeightRectangle: UnsafeMutablePointer<NSRect>?) -> NSDictionary? {
        characterAttributeReads += 1
        return nil
    }
    @objc func length() -> UInt {
        onLength?()
        return UInt(document.utf16.count)
    }
    @objc func selectedRange() -> NSRange {
        selectionReads += 1
        onSelection?()
        return selection
    }

    // The range the application names for its answer: the request unless
    // set; nil leaves it unset.
    var answeredRange: ((NSRange) -> NSRange?)?
    // The text it returns instead of the document's, if set.
    var answeredText: String?

    @objc(stringFromRange:actualRange:)
    func read(_ range: NSRange, actualRange: NSRangePointer?) -> String? {
        reads.append(range)
        onRead?()
        let reported = reportedDocument ?? document
        guard range.length <= limit, NSMaxRange(range) <= reported.utf16.count else { return nil }
        guard let answered = answeredRange.map({ $0(range) }) ?? range else {
            return (reported as NSString).substring(with: range)
        }
        actualRange?.pointee = answered
        if let answeredText { return answeredText }
        // A part of the request comes back as that part's text.
        let inside = answered.location >= range.location && NSMaxRange(answered) <= NSMaxRange(range)
        return (reported as NSString).substring(with: inside ? answered : range)
    }

    @objc(setMarkedText:selectionRange:replacementRange:)
    func write(_ value: NSAttributedString, cursor: NSRange, replacement: NSRange) {
        writes += 1
        lastMark = value
        lastCursor = cursor
        let implicit = mark.location != NSNotFound && mark.length > 0 ? mark : selection
        let target = replacement.location == NSNotFound ? implicit : replacement
        document = (document as NSString).replacingCharacters(in: target, with: value.string)
        mark = NSRange(location: target.location, length: value.length)
        let offset = cursor.location == NSNotFound ? value.length : cursor.location
        selection = NSRange(location: target.location + offset, length: cursor.length)
        onWrite?()
    }

    @objc(insertText:replacementRange:)
    func commit(_ text: String, replacement: NSRange) {
        commits += 1
        writes += 1
        let implicit = mark.location != NSNotFound && mark.length > 0 ? mark : selection
        let target = replacement.location == NSNotFound ? implicit : replacement
        document = (document as NSString).replacingCharacters(in: target, with: text)
        mark = NSRange(location: NSNotFound, length: 0)
        selection = NSRange(location: target.location + text.utf16.count, length: 0)
        onWrite?()
    }
}

@MainActor
struct EditProofTests {
    // Use real host observations and SDK outcomes throughout. Never substitute
    // a successful write when the adapter rejected it or could not confirm it.
    private func dispatch(_ event: Event.Kind, to rig: CoreRig, client: ProofClient,
                          answer: String? = nil, output: Reply? = nil) throws -> Disposition? {
        var next = event
        for _ in 0..<32 {
            switch rig.step(next) {
            case .idle: return nil
            case .finish(let disposition): return disposition
            case .perform(.prepare(let token)):
                next = HostAdapter.prepare(client, token: token, current: { rig.core.isCurrent(token) },
                                           suppressSuggestion: {
                    client.windowReads += 1
                    return true
                }, configure: { _ in
                    rig.preparedSettings
                })
            case .perform(.refreshSettings(let token, let caps)):
                #expect(caps == rig.core.capabilities)
                next = .host(token, .settingsRefreshed(rig.preparedSettings))
            case .perform(.recover(let token, let query)):
                let result = rig.host.recover(query, client: client) { rig.core.isCurrent(token) }
                next = .host(token, .recovered(result))
            case .perform(.observe(let token)):
                next = .host(token, .observed(rig.host.observe(client) { rig.core.isCurrent(token) }))
            case .perform(.check(let token, .mark(let range, let text, let protection, let length, let caret))):
                let status = rig.host.verify(client, range: range, text: text, protection: protection,
                                             knownLength: length, previousCaret: caret) {
                    rig.core.isCurrent(token)
                }
                next = .host(token, .checked(status))
            case .perform(.send(let request)):
                guard rig.core.beginRequest(request) else { throw CoreRig.Failure.invalidRequest }
                if case .resetContext = request.kind {
                    rig.log.append(.reset)
                    next = rig.accept(scriptedReply(), for: request)
                } else if case .key = request.kind, let response = output ?? answer.map({ scriptedReply($0) }) {
                    rig.log.append(.key)
                    next = rig.accept(response, for: request)
                    let hook = rig.duringSend
                    rig.duringSend = nil
                    try hook?(rig)
                } else { throw CoreRig.Failure.unexpectedCommand }
            case .perform(.write(let plan)):
                let result = rig.host.apply(plan, to: client, current: { rig.core.isCurrent(plan.token) },
                                            issue: { rig.core.issuePermit(plan) })
                next = .wrote(plan, result)
            case .perform(.present(let token, let presentation)):
                next = rig.presentationAnswer(token, presentation)
            case .perform(.check), .perform(.readSelection), .perform(.schedule), .perform(.external),
                 .openEmptyWordRegister:
                throw CoreRig.Failure.unexpectedCommand
            }
        }
        throw CoreRig.Failure.unterminated
    }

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

    private func applyMark(_ reply: Reply, to rig: CoreRig, client: ProofClient,
                           text: String, cursor: Int) throws -> NSAttributedString {
        let writes = client.writes
        let result = try dispatch(.key(rig.owner, .character), to: rig, client: client, output: reply)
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
        let clauses = [segment("どういう", highlighted: true), segment("こと")]
        if afterPreview {
            let preview = conversion(clauses, cursor: 4, live: true)
            let mark = try applyMark(preview, to: rig, client: client, text: "どういうこと", cursor: NSNotFound)
            verifyUnderline(mark, in: 0..<6, focused: false)
            #expect(client.characterAttributeReads == 0)
        }
        let reply = conversion(clauses, cursor: 4, live: false)
        let mark = try applyMark(reply, to: rig, client: client, text: "どういうこと", cursor: 4)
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
        let empty = try dispatch(.key(rig.owner, .character), to: rig, client: client, output: scriptedReply())
        #expect(empty == .consumed)
        #expect(client.writes == 0)
        #expect(client.mark.location == NSNotFound)
        let reply = conversion([segment("a"), segment("bc", highlighted: true), segment("def", scalarCount: 2)],
                               cursor: 0, live: false)
        let mark = try applyMark(reply, to: rig, client: client, text: "abcdef", cursor: 0)
        verifyUnderline(mark, in: 0..<1, focused: false)
        verifyUnderline(mark, in: 1..<3, focused: true)
        verifyUnderline(mark, in: 3..<6, focused: false)
    }

    // 1c4a350f6 CompositionConvertsCodePointCursorToUtf16.
    @Test(arguments: [false, true])
    func focusRangeCountsUTF16UnitsAndNoneUsesAThinLine(_ live: Bool) throws {
        let rig = try CoreRig(live: live)
        let client = ProofClient()
        let emoji = scriptedReply("😀あ", preeditCursor: 1)
        _ = try applyMark(emoji, to: rig, client: client, text: "😀あ", cursor: 2)
        let reply = conversion([segment("😀"), segment("bc", highlighted: true), segment("def")], cursor: 1, live: false)
        let mark = try applyMark(reply, to: rig, client: client, text: "😀bcdef", cursor: 2)
        verifyUnderline(mark, in: 0..<2, focused: false)
        verifyUnderline(mark, in: 2..<4, focused: true)
        verifyUnderline(mark, in: 4..<7, focused: false)
    }

    // 1c4a350f6 LiveConversionUsesDisplayedValueWithoutClauseFocus.
    @Test func liveSelectionDoesNotRequireReadingAndDisplayLengthsToAgree() throws {
        let rig = try CoreRig(live: true)
        let client = ProofClient()
        let reply = conversion([segment("愛", highlighted: true, key: "あい")], cursor: 2, live: true)
        let mark = try applyMark(reply, to: rig, client: client, text: "愛", cursor: NSNotFound)
        verifyUnderline(mark, in: 0..<1, focused: false)
    }

    // 1c4a350f6 ProcessOutputAppliesLiveConversionPresentation and
    // ExplicitCompositionRestoresSpecifiedSelectionAfterLiveConversion.
    @Test func liveOutputThenCompositionRestoresTheSpecifiedSelection() throws {
        let rig = try CoreRig(live: true)
        let client = ProofClient()
        let reply = conversion([segment("愛", highlighted: true)], cursor: 1, live: true)
        let mark = try applyMark(reply, to: rig, client: client, text: "愛", cursor: NSNotFound)
        verifyUnderline(mark, in: 0..<1, focused: false)
        _ = try applyMark(scriptedReply("あ"), to: rig, client: client, text: "あ", cursor: 1)
    }

    // mozc_imk_input_controller.mm verifyContinuingComposition/applyEdit:
    // uninterrupted typing uses the host's implicit mark, not a substring.
    @Test(arguments: [false, true], [false, true])
    func delayedHostReportsDuringOrdinaryTyping(live: Bool, laggingRange: Bool) throws {
        let rig = try CoreRig(live: live)
        let client = ProofClient()
        client.reportedDocument = "前日本過去の文後"
        if laggingRange { client.reportedMark = NSRange(location: 3, length: 1) }
        for text in ["き", "きょ", "きょう"] {
            let result = try dispatch(.key(rig.owner, .character), to: rig, client: client, answer: text)
            #expect(result == .consumed)
            #expect(client.document == "前日本\(text)後")
            #expect(client.mark == NSRange(location: 3, length: text.utf16.count))
        }
        #expect(client.reads.isEmpty)
        #expect(client.writes == 3)
        #expect(client.commits == 0)
        #expect(rig.log == [.key, .key, .key])
    }

    @Test(arguments: [false, true])
    func idleWithAnExistingHostMarkDoesNotEatKeystrokes(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let client = ProofClient()
        client.mark = NSRange(location: 1, length: 2)
        for text in ["あ", "あい"] {
            let result = try dispatch(.key(rig.owner, .character), to: rig, client: client, answer: text)
            #expect(result == .consumed)
            #expect(client.document == "前\(text)後")
        }
        #expect(client.writes == 2)
        #expect(client.commits == 0)
        #expect(rig.log == [.key, .key])
    }

    // A suspended edit has an interrupted owner. finishInterruptedMark and
    // newTypingTarget both reject Office fields; handleEvent returns NO.
    @Test(arguments: [false, true], ["com.microsoft.Word", "com.microsoft.Excel", "com.microsoft.Powerpoint"])
    func officeReactivationReturnsAnUnresolvableKey(live: Bool, bundle: String) throws {
        let client = ProofClient()
        client.bundle = bundle
        let doc = FakeDocument()
        doc.capabilities = try #require(HostAdapter.capabilities(client))
        let rig = try CoreRig(doc, live: live)
        _ = try dispatch(.key(rig.owner, .character), to: rig, client: client, answer: "きょう")
        _ = try dispatch(.deactivate(rig.owner), to: rig, client: client)
        rig.owner = Owner(controller: rig.owner.controller, field: rig.owner.field, activation: ActivationID(2))
        _ = try dispatch(.activate(rig.owner, live: rig.liveFields), to: rig, client: client)
        let disposition = try dispatch(.key(rig.owner, .character), to: rig, client: client, answer: "い")
        #expect(disposition == .passThrough)
        #expect(client.document == "前日本きょう後")
        #expect(client.writes == 1)
        #expect(client.bundleReads == 2)
        #expect(client.selectionReads == 0)
        #expect(client.reads.isEmpty)
        #expect(rig.log == [.key, .reset])
    }

    // mozc_imk_input_controller_test.mm @ 1c4a350f6:
    // SameFieldEndedMarkDoesNotReplaceCurrentSelection (kTyping, no click)
    // and ReturningToAnEndedMarkCannotSubmitTheOldEdit (kType).
    @Test(arguments: [false, true], [false, true])
    func endedMarkUsesOnlyTheNewSelection(live: Bool, returning: Bool) throws {
        let rig = try CoreRig(live: live)
        let client = ProofClient()
        client.document = "前後"
        client.selection = NSRange(location: 1, length: 0)
        let original = returning ? "きょう" : "この箸"
        _ = try dispatch(.key(rig.owner, .character), to: rig, client: client, answer: original)
        if returning { _ = try dispatch(.deactivate(rig.owner), to: rig, client: client) }
        client.mark = NSRange(location: returning ? NSNotFound : 4, length: 0)
        client.selection = NSRange(location: 4, length: 1)
        if returning {
            rig.owner = Owner(controller: rig.owner.controller, field: rig.owner.field, activation: ActivationID(2))
            _ = try dispatch(.activate(rig.owner, live: rig.liveFields), to: rig, client: client)
        }
        let result = try dispatch(.key(rig.owner, .character), to: rig, client: client,
                                  answer: returning ? "い" : "あ")
        #expect(result == .consumed)
        #expect(client.document == (returning ? "前きょうい" : "前この箸あ"))
        #expect(client.mark == NSRange(location: 4, length: 1))
        #expect(client.writes == 2)
        #expect(client.commits == 0)
        #expect(rig.log == [.key, .reset, .key])
    }

    let settings = InputSettings(mode: .hiragana, liveConversion: false,
                                 correctionContext: true, yenAsBackslash: false)

    @Test(arguments: [false, true], [false, true])
    func modeNoticeKeepsThePreparedFieldAndItsEdit(live: Bool, failure: Bool) throws {
        let rig = try CoreRig(live: live)
        let client = ProofClient()
        client.bundle = "com.microsoft.Word"
        client.document = "前後"
        client.selection = NSRange(location: 1, length: 0)
        try rig.deactivate()
        rig.owner = Owner(controller: rig.owner.controller, field: rig.owner.field, activation: ActivationID(2))
        _ = try dispatch(.activate(rig.owner, live: rig.liveFields), to: rig, client: client)
        let initial = rig.core.capabilities
        try #require(!initial.contains(.selectedRange))
        try #require(initial.contains(.suppressSuggestion))
        _ = try dispatch(.key(rig.owner, .character), to: rig, client: client, answer: "あ")
        let edit = try #require(rig.core.phase.mark?.version)
        let supportReads = client.supportReads
        client.bundle = "test.field"
        rig.preparedSettings = failure ? nil : InputSettings(
            mode: .hiragana, liveConversion: !live, correctionContext: false, yenAsBackslash: true)
        _ = try dispatch(.mode(rig.owner, failure ? .direct : .hiragana), to: rig, client: client)
        #expect(client.bundleReads == 1)
        #expect(client.windowReads == 1)
        #expect(client.supportReads == supportReads)
        #expect(rig.core.capabilities == initial)
        #expect(rig.core.settings.liveConversion == (failure ? live : !live))
        #expect(rig.core.settings.yenAsBackslash == !failure)
        #expect(rig.core.mode == .hiragana)
        #expect(rig.core.phase.mark?.version == edit)
        let answer = try dispatch(.key(rig.owner, .character), to: rig, client: client, answer: "あい")
        #expect(answer == .consumed)
        #expect(client.document == "前あい後")
        #expect(client.mark == NSRange(location: 1, length: 2))
        #expect(client.selectionReads == 0)
        #expect(client.reads.isEmpty)
        #expect(client.commits == 0)
    }

    @Test(arguments: [false, true])
    func bundleLookupExceptionLeavesTheFieldUnprepared(_ live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.deactivate()
        rig.owner = Owner(controller: rig.owner.controller, field: rig.owner.field, activation: ActivationID(2))
        guard case .perform(.prepare(let token)) = rig.step(.activate(rig.owner, live: rig.liveFields)) else {
            throw CoreRig.Failure.unexpectedCommand
        }
        // Missing bundleIdentifier raises an ObjC exception inside TitiqFieldBundle.
        let failure = HostAdapter.prepare(NSObject(), token: token, current: { rig.core.isCurrent(token) },
                                          suppressSuggestion: { false }, configure: { _ in
            Issue.record("An unidentified field was treated as a restricted one")
            return rig.preparedSettings
        })
        guard case .completed(_, .prepared(false, _, _)) = failure, case .idle = rig.step(failure) else {
            throw CoreRig.Failure.unexpectedCommand
        }
        try rig.notify(.mode(rig.owner, .hiragana))
        #expect(rig.core.capabilities.isEmpty)
        let answer = try rig.key(.character, character: "i")
        #expect(answer == .passThrough)
        #expect(rig.requests.isEmpty)
        #expect(rig.writes.isEmpty)
        #expect(rig.document.text == "前i後")
        #expect(rig.document.mark == nil)
    }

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
        for tool in dictionaryTools {
            let name = "example.Tool." + tool
            #expect(EditProof.capabilities(bundle: name, prefix: "example").contains(.suppressLiveConversion))
            for other in [name + ".Other", "other." + name, "exampleX.Tool." + tool] {
                #expect(!EditProof.capabilities(bundle: other, prefix: "example").contains(.suppressLiveConversion))
            }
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
        _ = host.context(client, settings: settings) { active }
        #expect(client.reads.isEmpty)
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

    @Test func longerRestoredReadUsesEarlierReadLimitAndTheOriginalRange() throws {
        let client = ProofClient()
        let host = try client.preparedHost()
        client.document = "前にほん後"
        client.mark = NSRange(location: 4, length: 3)
        client.selection = NSRange(location: 1, length: 3)
        client.limit = 2
        let span = try #require(DocumentRange(location: 1, length: 3))
        let valid = host.verify(client, range: span, text: "にほん",
                                protection: .normal, knownLength: 2) { true }
        #expect(valid == .current)
        #expect(client.reads.map(\.length) == [3, 2, 1])
        #expect(client.reads.map(\.location) == [1, 1, 3])
        client.onRead = { [weak client] in client?.selection = NSRange(location: 5, length: 0) }
        let changed = host.verify(client, range: span, text: "にほん",
                                  protection: .normal, knownLength: 2) { true }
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
        let valid = host.verify(client, range: span, text: "あ😀",
                                protection: .normal, knownLength: 2) { true }
        #expect(valid == .current)
        #expect(client.reads.map(\.length) == [3, 1, 2])
        #expect(client.reads.map(\.location) == [1, 1, 2])
    }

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

    @Test func adjacentMatchingWordCannotProveTheOriginalMark() throws {
        let client = ProofClient()
        let host = try client.preparedHost()
        let original = try #require(DocumentRange(location: 1, length: 2))
        client.document = "前東京日本"
        client.mark = NSRange(location: 3, length: 2)
        let valid = host.verify(client, range: original, text: "日本", protection: .normal) { true }
        #expect(valid == .changed)
        #expect(client.reads == [NSRange(location: 1, length: 2)])
    }

    @Test func anAnchoredEditRejectsUnreadableOrChangedText() throws {
        let client = ProofClient()
        let host = try client.preparedHost()
        client.limit = 0
        client.mark = NSRange(location: 1, length: 2)
        let span = try #require(DocumentRange(location: 1, length: 2))
        let resuming = host.verify(client, range: span, text: "日本", protection: .normal) { true }
        #expect(resuming == .unavailable)
        #expect(client.reads.count == 1)
        client.limit = 2
        client.document = "前東京後"
        let changed = host.verify(client, range: span, text: "日本", protection: .normal) { true }
        #expect(changed == .changed)
    }

    @Test(arguments: [true, false])
    func aSinglePermitCoversOneSDKWriteEvenIfTheOwnerChanges(_ reenter: Bool) throws {
        let rig = try CoreRig()
        let client = ProofClient()
        var active = true
        client.onWrite = { if reenter { active = false } }
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)) else {
            Issue.record("The first key must observe the document")
            return
        }
        let observation = rig.host.observe(client) { active }
        guard case .perform(.send(let request)) = rig.step(.host(token, .observed(observation))),
              rig.core.beginRequest(request),
              case .perform(.write(let plan)) = rig.step(rig.accept(scriptedReply("あ"), for: request)) else {
            Issue.record("Expected one write after sending the first key")
            return
        }
        let outcome = rig.host.apply(plan, to: client, current: { active }, issue: { rig.core.issuePermit(plan) })
        #expect(outcome == (reenter ? .targetChanged : .confirmed))
        #expect(client.writes == 1)
        #expect(client.document == "前日本あ後")
        switch rig.core.issuePermit(plan) {
        case .issued: Issue.record("The same write received a second permit")
        case .rejected: break
        }
    }

    @Test(arguments: [false, true])
    func immediateFirstCommitRequiresTheOriginalSelection(_ moved: Bool) throws {
        let rig = try CoreRig()
        let client = ProofClient()
        client.mark = NSRange(location: NSNotFound, length: NSNotFound)
        let reply = scriptedReply(commit: "　")
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .space)),
              case .perform(.send(let request)) = rig.step(.host(token, .observed(rig.host.observe(client) { true }))),
              rig.core.beginRequest(request),
              case .perform(.write(let plan)) = rig.step(rig.accept(reply, for: request)) else {
            Issue.record("Expected one insertion from the first Space")
            return
        }
        if moved { client.selection = NSRange(location: 1, length: 0) }
        let outcome = rig.host.apply(plan, to: client, current: { true }, issue: { rig.core.issuePermit(plan) })
        #expect(outcome == (moved ? .notAttempted : .confirmed))
        #expect(client.writes == (moved ? 0 : 1))
        #expect(client.document == (moved ? "前日本後" : "前日本　後"))
    }

    @Test func prefixCommitChecksLengthAndCaretAfterTheRead() throws {
        let client = ProofClient()
        let host = try client.preparedHost()
        let prefix = try #require(DocumentRange(location: 1, length: 2))
        let caret = try #require(DocumentRange(location: 3, length: 0))
        func confirmed(_ length: Int) -> Bool {
            host.verifyCommit(client, range: prefix, text: "日本",
                              selection: caret, documentLength: length) { true } == .current
        }
        #expect(!confirmed(5))
        #expect(confirmed(4))
        client.onRead = { [weak client] in client?.selection = NSRange(location: 4, length: 0) }
        #expect(!confirmed(4))
    }

    @Test func movedSelectionRejectsTheRemainderBeforeAskingForPermission() throws {
        let client = ProofClient()
        let host = try client.preparedHost()
        let owner = Owner(controller: ControllerID(1), field: FieldID(1), activation: ActivationID(1))
        let token = Token(owner: owner, operation: OperationID(1), edit: nil)
        let caret = try #require(DocumentRange(location: 3, length: 0))
        let span = try #require(DocumentRange(location: 1, length: 2))
        let prefix = try #require(SelectedText(range: span, text: "日本"))
        let anchor = WriteAnchor(original: caret, documentLength: 4, commitCursorOffset: 0, prefix: prefix)
        let cursor = try #require(MarkedRange(cursor: 1, in: "い"))
        let plan = WritePlan(token: token, ordinal: WriteOrdinal(2), protection: .normal,
                             target: .selection(caret), action: .mark("い", selection: cursor), anchor: anchor)
        client.onRead = { [weak client] in client?.selection = NSRange(location: 3, length: 1) }
        var asked = false
        let result = host.apply(plan, to: client, current: { true }, issue: {
            asked = true
            return .rejected
        })
        #expect(result == .notAttempted)
        #expect(!asked)
        #expect(client.writes == 0)
    }

    // The nested call must use the actual SDK path, including a second
    // observation of the outer mark while setMarkedText is still on stack.
    private func enter(_ text: String, into client: ProofClient, rig: CoreRig,
                       expecting target: WriteTarget) -> WriteOutcome? {
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)) else { return nil }
        func current() -> Bool { rig.core.isCurrent(token) }
        let observation = rig.host.observe(client, current: current)
        var step = rig.step(.host(token, .observed(observation)))
        if case .perform(.check(_, .mark(let range, let old, let protection, let length, let caret))) = step {
            let matches = rig.host.verify(client, range: range, text: old, protection: protection,
                                          knownLength: length, previousCaret: caret, current: current)
            step = rig.step(.host(token, .checked(matches)))
        }
        guard case .perform(.send(let request)) = step, case .key = request.kind,
              rig.core.beginRequest(request),
              case .perform(.write(let plan)) = rig.step(rig.accept(scriptedReply(text), for: request))
        else { return nil }
        #expect(plan.target == target)
        let outcome = rig.host.apply(plan, to: client, current: current) { rig.core.issuePermit(plan) }
        step = rig.step(.completed(token, .wrote(plan.ordinal, outcome)))
        if case .perform(.present(_, let shown)) = step { step = rig.step(rig.presentationAnswer(token, shown)) }
        guard case .finish(.consumed) = step else { return nil }
        return outcome
    }

    @Test(arguments: [false, true])
    func firstKeyWithoutAReportedMarkAndNestedSecondKey(_ live: Bool) throws {
        let rig = try CoreRig(live: live)
        let client = ProofClient()
        client.mark = NSRange(location: NSNotFound, length: NSNotFound)
        let report = HostAdapter.mark(in: client)
        #expect(report == .unavailable)
        let first = try #require(DocumentRange(location: 3, length: 1))
        var nested: WriteOutcome?
        client.onWrite = { [weak client] in
            guard let client else { return }
            client.onWrite = nil
            nested = enter("あい", into: client, rig: rig, expecting: .mark(first))
        }
        let outer = enter("あ", into: client, rig: rig, expecting: .noMark)
        #expect(outer == .targetChanged)
        #expect(nested == .confirmed)
        #expect(client.writes == 2)
        #expect(client.document == "前日本あい後")
        #expect(client.mark == NSRange(location: 3, length: 2))
        #expect(rig.core.phase.mark?.text == "あい")
    }

    @Test func unavailableMarkIsNotEvidenceOfEndingAnEarlierEdit() throws {
        let client = ProofClient()
        let host = try client.preparedHost()
        client.mark = NSRange(location: NSNotFound, length: NSNotFound)
        let span = try #require(DocumentRange(location: 1, length: 2))
        let caret = try #require(DocumentRange(location: 3, length: 0))
        let prefix = try #require(SelectedText(range: span, text: "日本"))
        let owner = Owner(controller: ControllerID(1), field: FieldID(1), activation: ActivationID(1))
        let edit = EditVersion(edit: EditID(1), revision: RevisionID(1))
        let token = Token(owner: owner, operation: OperationID(2), edit: edit)
        let cursor = try #require(MarkedRange(cursor: 1, in: "い"))
        for target: WriteTarget in [.mark(span), .selection(caret)] {
            let anchored = target == .mark(span)
            let anchor = WriteAnchor(original: anchored ? span : caret, documentLength: 4, commitCursorOffset: 0,
                                     priorText: anchored ? "日本" : nil,
                                     priorSelection: caret, prefix: anchored ? nil : prefix)
            let plan = WritePlan(token: token, ordinal: WriteOrdinal(2), protection: .normal,
                                 target: target, action: .mark("い", selection: cursor), anchor: anchor)
            let outcome = host.apply(plan, to: client, current: { true }, issue: {
                Issue.record("Missing mark did not prove the old edit ended")
                return .rejected
            })
            // Neither is written. Only the rest of a commit may try again.
            #expect(outcome == (anchored ? .notAttempted : .unproven))
        }
        #expect(client.writes == 0)
    }
}

extension EditProofTests {
    // Integrated RepeatedActivationDuringReturnKeepsTheCommit.
    @Test(arguments: [false, true])
    func repeatedActivationDuringReturnKeepsTheCommit(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let client = ProofClient()
        client.document = "前後"
        client.selection = NSRange(location: 1, length: 0)
        _ = try dispatch(.key(rig.owner, .character), to: rig, client: client, answer: "きょう")
        _ = try dispatch(.deactivate(rig.owner), to: rig, client: client)
        rig.owner = Owner(controller: rig.owner.controller, field: rig.owner.field, activation: ActivationID(2))
        _ = try dispatch(.activate(rig.owner, live: rig.liveFields), to: rig, client: client)
        rig.duringSend = { driver in
            client.onRead = {
                client.onRead = nil
                let repeatOwner = Owner(controller: driver.owner.controller, field: driver.owner.field,
                                        activation: ActivationID(3))
                guard case .idle = driver.step(.activate(repeatOwner, live: driver.liveFields)) else {
                    Issue.record("A duplicate activation retired the pending Return")
                    return
                }
            }
        }
        let answer = try dispatch(.key(rig.owner, .return), to: rig, client: client,
                                  output: scriptedReply(commit: "今日", undoID: 47))
        #expect(answer == .consumed)
        #expect(client.onRead == nil)
        #expect(client.document == "前今日後")
        #expect(client.commits == 1)
        #expect(rig.log == [.key, .key])
    }
}

extension EditProofTests {
    // KeyReadsTheTextOnceForMozcAndZenz, KeyWithoutZenzReadsForMozcOnly and
    // KeyWhoseZenzRequestFailsReadsForMozcOnly, without an interruption. One
    // read serves both the converter and the correction.
    enum Probe: CaseIterable { case answered, notUsed, failed }

    @Test(arguments: [false, true], Probe.allCases)
    func keyContextFollowsTheProbe(live: Bool, probe: Probe) throws {
        let rig = try CoreRig(live: live, probe: probe != .notUsed)
        let client = ProofClient()
        let text = "abcdefghijklmnopqrstuvwxyz0123"
        client.document = text
        client.selection = NSRange(location: 30, length: 0)
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)) else {
            throw CoreRig.Failure.unexpectedCommand
        }
        func current() -> Bool { rig.core.isCurrent(token) }
        rig.core.observeLength(rig.host.documentLength(client, current: current), for: token)
        var next = rig.step(.host(token, .observed(rig.host.observe(client, current: current))))
        if probe != .notUsed {
            guard case .perform(.send(let test)) = next, case .testKey = test.kind,
                  test.precedingLength == nil, rig.core.beginRequest(test) else {
                throw CoreRig.Failure.unexpectedCommand
            }
            next = rig.step(rig.accept(scriptedReply(consumed: false, sent: probe == .answered,
                                                     precedingLength: 24), for: test))
        }
        guard case .perform(.send(let request)) = next, case .key = request.kind else {
            throw CoreRig.Failure.unexpectedCommand
        }
        let length = request.precedingLength ?? 0
        #expect(length == (probe == .answered ? 24 : 0))
        // The same call the receiver makes just before sending the key.
        let context = rig.host.requestContext(client, request: request, reconversionLength: 0, current: current)
        #expect(client.reads.count == 1)
        #expect(context?.text == .normal(preceding: String(text.suffix(20)),
                                         correctionPreceding: probe == .answered ? String(text.suffix(24)) : nil))
    }

    enum ReadPoint: CaseIterable { case length, selection, firstRead, shorterRead }

    @Test(arguments: [false, true], ReadPoint.allCases)
    func changingTheTargetDuringContextQueriesCancelsTheUnsentKey(live: Bool, point: ReadPoint) throws {
        for changeField in [false, true] {
            let rig = try CoreRig(live: live, probe: true)
            let client = ProofClient()
            client.document = String(repeating: "あ", count: 300)
            client.selection = NSRange(location: 300, length: 0)
            client.limit = 100
            guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)) else {
                throw CoreRig.Failure.unexpectedCommand
            }
            func current() -> Bool { rig.core.isCurrent(token) }
            let report = rig.host.observe(client, current: current)
            let interrupt: () -> Void = {
                do {
                    if changeField {
                        try rig.activate(FakeDocument("別欄"))
                    } else {
                        try rig.notify(.click(rig.owner))
                    }
                } catch { Issue.record(error) }
            }
            if point == .length { client.onLength = interrupt }
            let length = rig.host.documentLength(client, current: current)
            rig.core.observeLength(length, for: token)
            let next = rig.step(.host(token, .observed(report)))
            let final: Step
            if point == .length {
                #expect(length == nil)
                final = next
            } else {
                guard case .perform(.send(let probe)) = next, case .testKey = probe.kind,
                      rig.core.beginRequest(probe),
                      case .perform(.send(let request)) = rig.step(rig.accept(
                        scriptedReply(consumed: false, precedingLength: 128), for: probe)),
                      case .key = request.kind, let limit = request.precedingLength else {
                    throw CoreRig.Failure.unexpectedCommand
                }
                if point == .selection { client.onSelection = interrupt }
                client.onRead = { [weak client] in
                    if client?.reads.count == (point == .firstRead ? 1 : 2) { interrupt() }
                }
                let context = rig.host.context(client, settings: request.context.settings,
                                               correctionLength: limit, current: current)
                #expect(context == nil)
                #expect(!rig.core.beginRequest(request))
                final = rig.step(.completed(request.token, .server(request.id, .cancelledBeforeCall)))
            }
            guard case .finish(let answer) = final else { throw CoreRig.Failure.noKeyAnswer }
            #expect(answer == (changeField ? .consumed : .passThrough))
            let expectedReads = point == .shorterRead ? [257, 100] : (point == .firstRead ? [257] : [])
            #expect(client.reads.map(\.length) == expectedReads)
            #expect(client.writes == 0)
            #expect(rig.writes.isEmpty)
            #expect(rig.session.reading.isEmpty)
            #expect(rig.session.commits == 0)
        }
    }
}

extension EditProofTests {
    @Test(arguments: [false, true])
    func settingsRefreshCarriesTheCurrentFieldCapabilitiesToTheNextKey(dictionaryActive: Bool) throws {
        let dictionary = FakeDocument()
        dictionary.capabilities = EditProof.capabilities(bundle: "example.Tool.DictionaryTool", prefix: "example")
        let ordinary = FakeDocument()
        ordinary.capabilities = EditProof.capabilities(bundle: "example.Tool.DictionaryTool.Other", prefix: "example")
        let previous = dictionaryActive ? ordinary : dictionary
        let current = dictionaryActive ? dictionary : ordinary
        let rig = try CoreRig(previous)
        let previousOwner = rig.owner
        try #require(rig.core.capabilities.contains(.suppressLiveConversion) == !dictionaryActive)
        try rig.activate(current)
        rig.clearLog()
        try #require(!rig.core.settings.correctionContext)

        guard case .perform(.refreshSettings(let token, let caps)) = rig.step(.mode(rig.owner, .hiragana))
        else { throw CoreRig.Failure.unexpectedCommand }
        #expect(token.owner == rig.owner && token.owner.field != previousOwner.field)
        #expect(caps == current.capabilities)
        #expect(caps.contains(.suppressLiveConversion) == dictionaryActive)

        try rig.notify(.host(token, .settingsRefreshed(correctionSettings(live: false))))
        try checkFirstKey(in: rig, live: false)
        #expect(previous.text == "前後" && current.text == "前あ後")
    }

    @Test(arguments: dictionaryTools)
    func returningFromDictionaryUsesOrdinarySettingsBeforeAnyModeNotification(tool: String) throws {
        let ordinary = FakeDocument()
        ordinary.capabilities = EditProof.capabilities(bundle: "example.Tool." + tool + ".Other", prefix: "example")
        let dictionary = FakeDocument()
        dictionary.capabilities = EditProof.capabilities(bundle: "example.Tool." + tool, prefix: "example")
        let rig = try CoreRig(ordinary, live: true, probe: true)
        let original = rig.owner
        rig.preparedSettings = correctionSettings(live: false)
        try rig.activate(dictionary)
        try #require(rig.owner.field != original.field && rig.core.capabilities.contains(.suppressLiveConversion))
        rig.clearLog()
        try checkFirstKey(in: rig, live: false)
        #expect(ordinary.text == "前後")

        rig.preparedSettings = correctionSettings(live: true)
        try rig.activate(ordinary)
        try #require(rig.owner.field == original.field && rig.owner != original)
        try #require(!rig.core.capabilities.contains(.suppressLiveConversion))
        rig.clearLog()
        try checkFirstKey(in: rig, live: true)
        for live in [true, false, true] {
            rig.clearLog()
            rig.preparedSettings = correctionSettings(live: live)
            try rig.notify(.mode(rig.owner, .hiragana))
            #expect(rig.log.filter { $0 == .refreshSettings }.count == 1)
            try checkFirstKey(in: rig, live: live)
        }
        #expect(ordinary.text == "前ああああ後" && dictionary.text == "前あ後")
    }

    private func correctionSettings(live: Bool) -> InputSettings {
        InputSettings(mode: .hiragana, liveConversion: live, correctionContext: true, yenAsBackslash: false)
    }

    private func checkFirstKey(in rig: CoreRig, live: Bool) throws {
        let current = rig.document
        let start = current.selection.lowerBound
        let expected = "前" + String(repeating: "あ", count: start) + "後"
        let owner = rig.owner
        try #require(rig.requests.isEmpty && current.mark == nil)
        let answer = try rig.press(.text("あ"))
        #expect(answer == .consumed)
        #expect(rig.log.filter { $0 == .testKey || $0 == .key } == [.testKey, .key])
        #expect(rig.requests.count == 2)
        #expect(rig.requests.allSatisfy {
            $0.token.owner == owner && $0.context.capabilities == current.capabilities &&
                $0.context.settings.correctionContext && $0.context.settings.liveConversion == live
        })
        try #require(current.mark == start..<(start + 1) && current.markedText == "あ")
        let enter = try rig.press(.enter)
        #expect(enter == .consumed)
        #expect(current.text == expected && current.mark == nil && current.selection == (start + 1)..<(start + 1))
    }
}

private let dictionaryTools = ["DictionaryCostInspector", "DictionaryTool", "WordRegisterDialog"]
