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

// Observe the registration window itself, whether it is already key or
// becomes key after SwiftUI has attached the fields.
private struct RegistrationWindow: NSViewRepresentable {
    let finish: (Bool) -> Void

    final class Observer: NSView {
        var finish: ((Bool) -> Void)?
        private let event = NSWindow.didBecomeKeyNotification
        private let resignation = NSWindow.didResignKeyNotification

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: event, object: nil)
            NotificationCenter.default.removeObserver(self, name: resignation, object: nil)
            guard let window, finish != nil else { return }
            if window.isKeyWindow {
                // Finish attaching the SwiftUI fields before updating focus.
                NotificationCenter.default.addObserver(
                    self, selector: #selector(resignedKey(_:)), name: resignation, object: window)
                DispatchQueue.main.async { [weak self, weak window] in
                    self?.complete(apply: self?.window === window && window?.isKeyWindow == true)
                }
            } else {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(becameKey(_:)), name: event, object: window)
            }
        }

        @objc private func becameKey(_ notification: Notification) {
            complete(apply: window?.isKeyWindow == true)
        }

        @objc private func resignedKey(_ notification: Notification) {
            complete(apply: false)
        }

        private func complete(apply: Bool) {
            guard let action = finish else { return }
            NotificationCenter.default.removeObserver(self, name: event, object: nil)
            NotificationCenter.default.removeObserver(self, name: resignation, object: nil)
            finish = nil
            action(apply)
        }
    }

    func makeNSView(context: Context) -> Observer {
        let observer = Observer()
        observer.finish = finish
        return observer
    }

    func updateNSView(_ view: Observer, context: Context) {}
}

public struct WordFields: View {
    public enum Field: Hashable { case word, reading }
    @Binding var entry: Word
    let parts: [String]
    let onFinishWord: () -> Void
    private enum Phase { case waitingForWindow, initialMove, editing }
    let registrationFocus: Field?
    @FocusState private var focus: Field?
    @State private var phase = Phase.waitingForWindow
    public init(_ entry: Binding<Word>, parts: [String],
                registrationFocus: Field? = nil,
                onFinishWord: @escaping () -> Void = {}) {
        _entry = entry; self.parts = parts
        self.registrationFocus = registrationFocus
        self.onFinishWord = onFinishWord
    }
    private func field(_ key: WritableKeyPath<Word, String>) -> Binding<String> {
        Binding(get: { entry[keyPath: key] }, set: {
            entry[keyPath: key] = registrationFocus != nil ? String($0.prefix(100)) : $0
        })
    }
    public var body: some View {
        let reading = TextField("よみ", text: field(\.reading))
            .accessibilityLabel("よみ").focused($focus, equals: .reading)
        let word = TextField("単語", text: field(\.word))
            .accessibilityLabel("単語").focused($focus, equals: .word)
        if let registrationFocus {
            word
            reading
                .background(RegistrationWindow { apply in
                    guard phase == .waitingForWindow else { return }
                    phase = apply ? .initialMove : .editing
                    if apply { focus = registrationFocus }
                })
                .onChange(of: focus) { value in
                    guard phase != .waitingForWindow else { return }
                    // Only the initial move to the reading has already tried completion.
                    let initialReading = phase == .initialMove && registrationFocus == .reading && value == .reading
                    phase = .editing
                    if !initialReading && value != .word && entry.reading.isEmpty { onFinishWord() }
                }
        } else {
            reading
            word
        }
        Picker("品詞", selection: $entry.pos) { ForEach(parts, id: \.self) { Text($0).tag($0) } }
        if registrationFocus == nil {
            TextField("コメント", text: $entry.comment).accessibilityLabel("コメント")
        }
    }
}
