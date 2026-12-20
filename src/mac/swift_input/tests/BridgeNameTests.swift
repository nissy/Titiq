// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
import TitiqBridge
import TitiqReplyFixture
@testable import TitiqInput

// The values that cross the bridge, by name (#345, #356). MozcBridge_test and
// RendererBridge_test check the bridge's side.
struct BridgeNameTests {
    // From each protobuf value (protocol/commands.proto, candidate_window.proto)
    // to Core's name, through the bridge (#356). A value without a name never
    // enables direct input, never reads as success and names no category.
    @Test(arguments: [(Int32(0), .direct), (1, .hiragana), (2, .fullKatakana), (3, .halfASCII),
                      (4, .fullASCII), (5, .halfKatakana), (6, nil), (40, nil)]
          as [(Int32, InputMode?)])
    func modeIsNamedByTheBridge(wire: Int32, mode: InputMode?) {
        let reply = Reply(TitiqEnumReply(wire, -1, -1))
        #expect(reply.mode == mode)
        #expect(reply.status?.mode == mode)
        #expect(reply.status?.comebackMode == mode)
    }

    @Test(arguments: [(Int32(0), .success), (1, .failure), (2, .restoreFailed), (3, .other),
                      (20, .other)] as [(Int32, Reply.Error)])
    func errorIsNamedByTheBridge(wire: Int32, error: Reply.Error) {
        #expect(Reply(TitiqEnumReply(-1, wire, -1)).error == error)
    }

    // An absent code is not an unknown one: only the first can be success.
    @Test func anAbsentErrorIsNotAnUnknownOne() {
        #expect(Reply(TitiqEnumReply(-1, -1, -1)).error == nil)
        #expect(Reply(TitiqEnumReply(-1, -1, -1)).mode == nil)
    }

    @Test(arguments: [(Int32(0), .conversion), (1, .prediction), (2, .suggestion),
                      (3, .transliteration), (4, .usage), (9, nil)] as [(Int32, CandidateCategory?)])
    func categoryIsNamedByTheBridge(wire: Int32, category: CandidateCategory?) {
        #expect(Reply(TitiqEnumReply(-1, -1, wire)).candidates?.category == category)
    }

    // Each direction on its own, by name: a mix-up made the same way both
    // ways would pass a round trip.
    @Test func coreNamesTheBridgeValuesItSends() {
        let modes: [(InputMode, TitiqInputMode)] = [
            (.direct, .direct), (.hiragana, .hiragana), (.fullKatakana, .fullKatakana),
            (.halfASCII, .halfASCII), (.fullASCII, .fullASCII), (.halfKatakana, .halfKatakana)]
        for (mode, raw) in modes {
            #expect(mode.bridged == raw)
            #expect(InputMode(raw) == mode)
        }
        #expect(modes.count == InputMode.allCases.count)
        let categories: [(CandidateCategory, TitiqCandidateCategory)] = [
            (.conversion, .conversion), (.prediction, .prediction), (.suggestion, .suggestion),
            (.transliteration, .transliteration), (.usage, .usage)]
        for (category, raw) in categories {
            #expect(category.bridged == raw)
            #expect(CandidateCategory(raw) == category)
        }
        let kinds: [(CandidateAction.Kind, TitiqRowAction)] = [
            (.select, .select), (.highlight, .highlight), (.submit, .submit), (.pin, .pin), (.unpin, .unpin)]
        for (kind, raw) in kinds {
            #expect(kind.bridged == raw)
            #expect(CandidateAction.Kind(raw) == kind)
        }
        let errors: [(TitiqReplyError, Reply.Error)] = [
            (.success, .success), (.failure, .failure), (.restoreFailed, .restoreFailed), (.other, .other)]
        for (raw, error) in errors { #expect(Reply.Error(raw) == error) }
    }
}
