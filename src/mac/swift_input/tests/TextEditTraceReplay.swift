// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// The model removes the old mark. The measured difference is the report.
// DocumentClient exposes .unavailable as {NSNotFound, NSNotFound} over ObjC.
// The control differs only in reporting {NSNotFound, 0} for the same document.
@MainActor
struct TextEditTraceReplay {
    enum Report: CaseIterable { case originalModel, textEdit }

    @Test(arguments: Report.allCases)
    func partialCommit(_ report: Report) throws {
        try replay(report, live: true, converted: "今日はいい天気", suffix: "いい天気")
    }

    @Test(arguments: Report.allCases)
    func continuingInput(_ report: Report) throws {
        try replay(report, live: false, converted: "今日は", suffix: "い")
    }

    enum Change: CaseIterable { case moved, originalSuffix, changedPrefix, unreadable, retry }

    @Test(arguments: [false, true], Change.allCases)
    func transitionAloneDoesNotAuthorizeInsertion(live: Bool, change: Change) throws {
        let doc = FakeDocument("前後", selection: 1..<1)
        let rig = try CoreRig(doc, live: live)
        rig.viaHost = true
        try rig.key(.character, scriptedReply("今日はいい天気", live: live))
        try #require(doc.mark == 1..<8)
        rig.clearLog()
        rig.afterWrite = { _ in
            try #require(doc.text == "前今日は後")
            doc.reportedMark = .unavailable
            switch change {
            case .moved: doc.selection = 5..<5
            case .originalSuffix:
                try doc.replace("いい天気", at: 4..<4)
                doc.selection = 4..<4
            case .changedPrefix: try doc.replace("昨日は", at: 1..<4)
            case .unreadable, .retry: doc.readable = false
            }
        }
        try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: false))
        if case .retry = change {
            doc.readable = true
            let navigation = try rig.drive(.key(rig.owner, .arrow), reply: nil, then: nil)
            #expect(navigation == .passThrough)
        }
        #expect(doc.mark == nil)
        #expect(!rig.log.contains(.mark))
        #expect(doc.text == (change == .originalSuffix ? "前今日はいい天気後" :
                            (change == .changedPrefix ? "前昨日は後" : "前今日は後")))
        if case .retry = change {
            doc.reportedMark = nil
            try rig.key(.return, scriptedReply(commit: "いい天気"))
            #expect(doc.mark == nil && doc.text == "前今日はいい天気後")
            #expect(rig.log.filter { $0 == .mark }.count == 1)
        }
    }

    private func replay(_ report: Report, live: Bool, converted: String, suffix: String) throws {
        let doc = FakeDocument("", selection: 0..<0)
        let rig = try CoreRig(doc, live: live)
        rig.viaHost = true
        try rig.key(.character, scriptedReply(converted, live: live))
        try rig.key(.space, scriptedReply(converted, live: false))
        try #require(doc.markedText == converted)
        doc.selection = 0..<3
        rig.clearLog()
        rig.afterWrite = { _ in
            try #require(doc.text == "今日は")
            try #require(doc.selection == 3..<3 && doc.mark == nil)
            if case .textEdit = report {
                doc.onMarkRead = { [weak doc = doc] in
                    guard let doc else { return }
                    doc.reportedMark = doc.mark == nil ? .unavailable : nil
                }
            }
        }
        let first = try rig.key(live ? .other : .character,
                                scriptedReply(suffix, commit: "今日は", live: false))
        let intermediate = doc.text
        let marked = doc.markedText
        let enter = try rig.press(.enter)
        let expected = "今日は" + suffix
        #expect(first == .consumed)
        #expect(intermediate == expected && marked == suffix,
                "before Return: \(intermediate.debugDescription) marked=\(marked != nil)")
        #expect(enter == .consumed)
        #expect(doc.text == expected && doc.mark == nil,
                "after Return: \(doc.text.debugDescription) outcomes=\(rig.outcomes) log=\(rig.log)")
    }
}
