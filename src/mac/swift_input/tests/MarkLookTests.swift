// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import AppKit
import Carbon
import InputMethodKit
import Testing
import TitiqBridge
@testable import TitiqInput

@MainActor
private final class MarkClient: NSObject {
    private(set) var mark: NSAttributedString?
    @objc(setMarkedText:selectionRange:replacementRange:)
    func setMarkedText(_ text: NSAttributedString, selectionRange: NSRange, replacementRange: NSRange) {
        mark = text
    }
}

// Each test builds its own look; none changes the one the product uses, so
// other tests keep the fallback whatever runs first.
@MainActor
struct MarkLookTests {
    // IMK's own dictionaries, as the original controller compared them. The
    // clause number can change between calls: compare keys, not values.
    @Test func keepsSystemAttributesForNormalAndFocusedClauses() throws {
        let controller = try #require(IMKInputController(server: nil, delegate: nil, client: nil))
        let mark = try #require(MarkLook(controller).mark("abcdef", highlights: [1..<3]))
        let client = MarkClient()
        #expect(TitiqSetMarkedText(client, mark, NSRange(location: 0, length: 0),
                                   NSRange(location: NSNotFound, length: 0)))
        let written = try #require(client.mark)
        #expect(written.string == "abcdef")
        for (range, focused) in [(NSRange(location: 0, length: 1), false),
                                 (NSRange(location: 1, length: 2), true),
                                 (NSRange(location: 3, length: 3), false)] {
            let style = focused ? kTSMHiliteSelectedConvertedText : kTSMHiliteConvertedText
            let system = try #require(controller.mark(forStyle: Int(style),
                                                      at: NSRange(location: NSNotFound, length: 0)))
            let underline = try #require(system[NSAttributedString.Key.underlineStyle] as? NSObject)
            var actual = NSRange()
            let attributes = written.attributes(at: range.location, effectiveRange: &actual)
            #expect(actual == range)
            #expect((attributes[.underlineStyle] as? NSObject)?.isEqual(underline) == true)
            let color = focused ? NSColor.textColor : NSColor.tertiaryLabelColor
            #expect((attributes[.underlineColor] as? NSColor) == color)
            var keys = Set(system.keys.compactMap { $0 as? NSAttributedString.Key })
            keys.insert(.underlineColor)
            #expect(keys == Set(attributes.keys))
        }
    }

    // A highlight that leaves the text writes nothing: building the mark
    // threw inside the call before (#302), and Swift cannot catch that.
    @Test func highlightOutsideTheTextWritesNothing() {
        #expect(MarkLook(nil).mark("abc", highlights: [2..<4]) == nil)
        #expect(MarkLook(nil).mark("abc", highlights: [3..<3]) != nil)
        #expect(MarkLook(nil).mark("😀", highlights: [0..<2]) != nil)
        #expect(MarkLook(nil).mark("😀", highlights: [0..<3]) == nil)
    }
}
