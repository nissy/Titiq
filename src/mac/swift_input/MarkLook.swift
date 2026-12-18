// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import AppKit
import Carbon
import InputMethodKit

// The look of a mark (#302). The IMK dictionary for an unspecified range is
// independent of the document: keep the system attributes, but let the
// host's appearance select the underline colors. Built here and handed to
// TitiqSetMarkedText, which only calls the client.
struct MarkLook {
    typealias Attributes = [NSAttributedString.Key: Any]

    let converted: Attributes
    let focused: Attributes

    // IMK gives the same dictionaries to every controller of the process;
    // each controller sets them when it is created, so the latest one's are
    // used. Until then, and without a controller, the fallback is used.
    @MainActor static var current = MarkLook(nil)

    init(_ controller: IMKInputController?) {
        converted = Self.attributes(controller, focused: false)
        focused = Self.attributes(controller, focused: true)
    }

    // nil when a highlight leaves the text: nothing is written, as when
    // building the mark failed before.
    func mark(_ text: String, highlights: [Range<Int>]) -> NSAttributedString? {
        let length = text.utf16.count
        guard highlights.allSatisfy({ $0.lowerBound >= 0 && $0.upperBound <= length }) else { return nil }
        let mark = NSMutableAttributedString(string: text, attributes: converted)
        for range in highlights { mark.setAttributes(focused, range: NSRange(range)) }
        return mark
    }

    private static func attributes(_ controller: IMKInputController?, focused: Bool) -> Attributes {
        let style = focused ? kTSMHiliteSelectedConvertedText : kTSMHiliteConvertedText
        var result: Attributes = [:]
        if let system = controller?.mark(forStyle: Int(style), at: NSRange(location: NSNotFound, length: 0)) {
            for (key, value) in system {
                guard let name = key.base as? String else { continue }
                result[NSAttributedString.Key(name)] = value
            }
        } else {
            let underline: NSUnderlineStyle = focused ? .thick : .single
            result[.underlineStyle] = underline.rawValue
        }
        result[.underlineColor] = focused ? NSColor.textColor : NSColor.tertiaryLabelColor
        return result
    }
}
