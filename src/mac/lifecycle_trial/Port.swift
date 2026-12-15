// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import Foundation

@objc public enum TQTrialWrite: Int { case notOffered, returned, unknown }

@objcMembers public final class TQTrialObserved: NSObject {
    public let host: AnyObject?
    public let secure: Bool
    public let marked: NSValue?
    public let text: String?
    public let length: NSNumber?
    public let caret: NSValue?
    public let revision: NSNumber?
    @objc(initWithHost:secure:marked:text:caret:length:revision:)
    public init(host: AnyObject?, secure: Bool, marked: NSValue?, text: String?,
                caret: NSValue?, length: NSNumber?, revision: NSNumber?) {
        self.host = host
        self.secure = secure
        self.marked = marked
        self.text = text
        self.length = length
        self.caret = caret
        self.revision = revision
    }
}

@objcMembers public final class TQTrialSegment: NSObject {
    public let text: String
    public let highlighted: Bool
    @objc(initWithText:highlighted:)
    public init(text: String, highlighted: Bool) {
        self.text = text
        self.highlighted = highlighted
    }
}

@objcMembers public final class TQTrialUndoFacts: NSObject {
    public let tag: NSNumber?
    public let callback: Bool
    public let offset: NSNumber?
    public let length: NSNumber?
    public let textResult: Bool

    @objc(initWithTag:callback:offset:length:textResult:)
    public init(tag: NSNumber?, callback: Bool, offset: NSNumber?, length: NSNumber?,
                textResult: Bool) {
        self.tag = tag
        self.callback = callback
        self.offset = offset
        self.length = length
        self.textResult = textResult
    }
}

@objcMembers public final class TQTrialReply: NSObject {
    public let received: Bool
    public let consumed: Bool
    public let hasOtherEffects: Bool
    public let result: String?
    public let resultCursorOffset: Int
    public let preedit: [TQTrialSegment]?
    public let live: Bool
    public let preeditCaretUTF16: Int
    public let undo: TQTrialUndoFacts
    @objc(initReceived:consumed:effects:result:offset:segments:caret:live:undo:)
    public init(received: Bool, consumed: Bool, hasOtherEffects: Bool, result: String?,
                resultCursorOffset: Int, preedit: [TQTrialSegment]?, preeditCaretUTF16: Int,
                live: Bool, undo: TQTrialUndoFacts) {
        self.undo = undo
        self.received = received
        self.consumed = consumed
        self.hasOtherEffects = hasOtherEffects
        self.result = result
        self.resultCursorOffset = resultCursorOffset
        self.preedit = preedit
        self.live = live
        self.preeditCaretUTF16 = preeditCaretUTF16
    }
}

@objcMembers public final class TQTrialEdit: NSObject {
    public let isCommit: Bool
    public let text: String
    public let selection: NSRange
    public let replacement: NSRange
    public let styled: NSAttributedString?
    init(commit: Bool, text: String, selection: NSRange, replacement: NSRange,
         styled: NSAttributedString? = nil) {
        isCommit = commit
        self.text = text
        self.selection = selection
        self.replacement = replacement
        self.styled = styled
    }
}

// Read only the evidence this operation needs. The same query is usable
// during observation and again immediately before a host write.
@objcMembers public final class TQTrialQuery: NSObject {
    public let probe: NSValue?
    public let needsLength: Bool
    public let needsCaret: Bool

    init(probe: NSRange? = nil, needsLength: Bool = false, needsCaret: Bool = false) {
        self.needsCaret = needsCaret
        self.probe = probe.map { NSValue(range: $0) }
        self.needsLength = probe != nil || needsLength
    }
}

@objc public protocol TQTrialPort: AnyObject {
    @objc(trialOpenSession)
    func openSession() -> AnyObject?
    @objc(trialObserveHost:query:authorizeRead:)
    func observe(host: AnyObject, query: TQTrialQuery,
                 authorizeRead: (TQTrialObserved) -> Bool) -> TQTrialObserved
    @objc(trialSend:session:secure:)
    func send(_ key: AnyObject, session: AnyObject, secure: Bool) -> TQTrialReply
    @objc(trialUndo:session:prepare:)
    func undo(_ tag: UInt64, session: AnyObject, prepare: Bool) -> TQTrialReply
    // Do not call the writer without consuming the Swift permission *after*
    // the last AppKit getter has returned. Password never reads body/selection.
    @objc(trialOffer:host:query:authorizeRead:authorize:)
    func offer(_ edit: TQTrialEdit, host: AnyObject, query: TQTrialQuery,
               authorizeRead: (TQTrialObserved) -> Bool,
               authorize: (TQTrialObserved) -> Bool) -> TQTrialWrite
}

struct Preedit {
    let styled: NSAttributedString
    let selection: NSRange

    init?(_ segments: [TQTrialSegment], live: Bool, caret: Int) {
        let rendered = NSMutableAttributedString(string: "")
        for segment in segments {
            let focused = !live && segment.highlighted
            rendered.append(NSAttributedString(string: segment.text, attributes: [
                .underlineStyle: (focused ? NSUnderlineStyle.thick : .single).rawValue,
                .underlineColor: focused ? NSColor.textColor : NSColor.tertiaryLabelColor
            ]))
        }
        guard rendered.length > 0, caret >= 0, caret <= rendered.length else { return nil }
        styled = rendered
        selection = NSRange(location: live ? NSNotFound : caret, length: 0)
    }
    func at(_ range: NSRange) -> TQTrialEdit {
        TQTrialEdit(commit: false, text: styled.string, selection: selection, replacement: range,
                    styled: styled)
    }
}
