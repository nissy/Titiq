// SPDX-License-Identifier: BSD-3-Clause
import Foundation

@objc(TQWordRegisterInitial)
public final class WordRegisterInitialValues: NSObject {
    private static let selectionKey = "TITIQ_REGISTER_WORD"

    private static func initial(_ value: String) -> String {
        String(value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "").prefix(100))
    }

    @objc(environmentForSelection:)
    public static func environment(forSelection selection: String?) -> [String: String] {
        // The former C-string handoff stopped at the first NUL.
        let text = String((selection ?? "").prefix { $0 != "\0" })
        return [selectionKey: initial(text)]
    }

    public static func values(read: (String) -> String?) -> (word: String, reading: String) {
        if let word = read(selectionKey) {
            // Even an empty selection owns this launch. Trimming again could
            // remove a space that was the 100th character of a longer word.
            return (word, "")
        }
        return (initial(read("default_entry_of_word_register") ?? ""),
                initial(read("default_reading_entry_of_word_register") ?? ""))
    }
}
