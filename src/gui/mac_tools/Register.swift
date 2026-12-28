// SPDX-License-Identifier: BSD-3-Clause
import Darwin
import SwiftUI
import ToolUI
import LexiconUI
import WordRegisterInitial

private extension Word {
    mutating func completeReading(using model: Lexicon) {
        guard reading.isEmpty, !word.isEmpty else { return }
        reading = model.bridge.reading(forWord: word)
    }
}

private struct Registration: View {
    @StateObject private var model: Lexicon
    @State private var entry: Word
    private let initialFocus: WordFields.Field

    // runTool creates this root once per window, before it becomes key.
    init() {
        let initial = WordRegisterInitialValues.values { key in
            guard let value = getenv(key) else { return nil }
            return String(cString: value)
        }
        let lexicon = Lexicon(showWords: false)
        var initialEntry = Word()
        initialEntry.word = initial.word
        initialEntry.reading = initial.reading
        initialEntry.completeReading(using: lexicon)
        _model = StateObject(wrappedValue: lexicon)
        _entry = State(initialValue: initialEntry)
        initialFocus = initialEntry.word.isEmpty ? .word : .reading
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                WordFields($entry, parts: model.parts, registrationFocus: initialFocus) {
                    entry.completeReading(using: model)
                }
                Picker("登録先の辞書", selection: $model.selected) {
                    ForEach(model.dictionaries) { Text($0.name).tag(Optional($0.id)) }
                }
            }
            if let message = model.message { Text(message).foregroundStyle(.secondary).textSelection(.enabled) }
            HStack {
                Button("辞書ツールを開く") {
                    // Release the file lock before the other app opens the same database.
                    model.bridge.close()
                    siblingTool("DictionaryTool") { error in
                        if let error {
                            model.open()
                            model.message = error.localizedDescription
                        } else {
                            NSApp.terminate(nil)
                        }
                    }
                }
                Spacer()
                Button("キャンセル") { NSApp.terminate(nil) }.keyboardShortcut(.cancelAction)
                Button("登録") {
                    guard model.save(entry) else { return }
                    if let notice = model.message {
                        let alert = NSAlert()
                        alert.messageText = notice
                        alert.runModal()
                    }
                    NSApp.terminate(nil)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(entry.reading.isEmpty || entry.word.isEmpty || model.selected == nil)
            }
            if model.selected == nil { Button("辞書を再読み込み") { model.open() } }
        }.padding(18).frame(minWidth: 440)
    }
}
@main enum Register {
    @MainActor static func main() { runTool("Titiq 単語登録", size: CGSize(width: 500, height: 235)) { Registration() } }
}
