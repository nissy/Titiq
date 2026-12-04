// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import DictionaryBridge

public struct DictionaryItem: Identifiable {
    public let id: UInt64
    public let name: String
}
public struct Word: Identifiable {
    public let id: Int
    public var reading = "", word = "", pos = "名詞", comment = ""
    public init(id: Int = -1) { self.id = id }
}
public final class Lexicon: ObservableObject {
    public let bridge = MKDictionary()
    @Published public private(set) var dictionaries: [DictionaryItem] = []
    @Published public private(set) var words: [Word] = []
    @Published public var selected: UInt64? { didSet { if oldValue != selected { loadWords() } } }
    @Published public var message: String?
    public let parts: [String]
    private let showWords: Bool
    public init(showWords: Bool) {
        self.showWords = showWords
        parts = bridge.partsOfSpeech()
        open()
    }
    public func open() {
        if let error = bridge.open() { message = error } else { refresh() }
    }
    private func loadWords() {
        guard showWords, let id = selected else { words = []; return }
        words = bridge.entries(id).enumerated().map { index, cells in
            var entry = Word(id: index)
            entry.reading = cells[0]; entry.word = cells[1]; entry.pos = cells[2]; entry.comment = cells[3]
            return entry
        }
    }
    private func refresh() {
        dictionaries = bridge.dictionaries().compactMap {
            guard let id = ($0["id"] as? NSNumber)?.uint64Value, let name = $0["name"] as? String else { return nil }
            return DictionaryItem(id: id, name: name)
        }
        if dictionaries.contains(where: { $0.id == selected }) {
            loadWords()
        } else {
            selected = dictionaries.first?.id
        }
    }
    @discardableResult public func finish(_ error: String?) -> Bool {
        refresh()
        message = error ?? bridge.notice
        return error == nil
    }
    public func save(_ entry: Word) -> Bool {
        guard let selected else { return false }
        return finish(bridge.writeEntry(selected, index: entry.id, reading: entry.reading,
                                         word: entry.word, pos: entry.pos, comment: entry.comment))
    }
}
public struct WordFields: View {
    @Binding var entry: Word
    let parts: [String]
    let onFinishWord: () -> Void
    let registration: Bool
    @FocusState private var focus: Int?
    public init(_ entry: Binding<Word>, parts: [String], registration: Bool = false,
                onFinishWord: @escaping () -> Void = {}) {
        _entry = entry; self.parts = parts; self.registration = registration; self.onFinishWord = onFinishWord
    }
    private func field(_ key: WritableKeyPath<Word, String>) -> Binding<String> {
        Binding(get: { entry[keyPath: key] }, set: { entry[keyPath: key] = registration ? String($0.prefix(100)) : $0 })
    }
    public var body: some View {
        let reading = TextField("よみ", text: field(\.reading)).accessibilityLabel("よみ").focused($focus, equals: 1)
        let word = TextField("単語", text: field(\.word)).accessibilityLabel("単語").focused($focus, equals: 0)
        Group {
            if registration { word; reading } else { reading; word }
            Picker("品詞", selection: $entry.pos) { ForEach(parts, id: \.self) { Text($0).tag($0) } }
            if !registration { TextField("コメント", text: $entry.comment).accessibilityLabel("コメント") }
        }.onChange(of: focus) { value in
            if registration && value != 0 && entry.reading.isEmpty { onFinishWord() }
        }
    }
}
