// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import SettingsBridge

private let labels = Bundle.main.url(forResource: "KeymapLabels", withExtension: "plist")
    .flatMap { NSDictionary(contentsOf: $0) as? [String: String] } ?? [:]
func keymapLabel(_ raw: String) -> String {
    if raw.hasPrefix("Delay(") { return "待機 " + raw.dropFirst(6).dropLast() + " ms" }
    return labels[raw] ?? raw
}
let hiraganaCommit = "ConvertToHiragana|Commit"
func sequenceError(_ commands: [String], mode: String, available: Set<String>, client: MKSettingsClient) -> String? {
    if commands.isEmpty { return "操作を追加してください。" }
    if let error = sequenceOrderError(commands) { return error }
    for (index, command) in commands.enumerated() {
        if command.hasPrefix("Delay("), command.hasSuffix(")") {
            let digits = command.dropFirst(6).dropLast()
            guard (1...4).contains(digits.utf8.count), digits.utf8.allSatisfy({ (48...57).contains($0) }),
                  let milliseconds = Int(digits), milliseconds <= 5000 else {
                return "待機時間は0〜5000 msの整数で指定してください。"
            }
            continue
        }
        guard available.contains(client.canonicalCommand(command)), command != "Delay" else {
            return "操作を確認してください：" + command
        }
        if index == 0 && !client.mode(mode, accepts: command) {
            return "このモードでは最初の操作に「" + keymapLabel(command) + "」を指定できません。"
        }
    }
    return nil
}

private func sequenceOrderError(_ commands: [String]) -> String? {
    if commands.first?.hasPrefix("Delay(") == true { return "待機は2番目以降に指定してください。" }
    for (index, command) in commands.enumerated() {
        if ["RevertZenzToMozc", "BlockVisibleZenzCorrection"].contains(command) && commands.count != 1 {
            return "この操作は単独で割り当ててください。"
        }
        if ["ForceZenzLiveCorrection", "ForceZenzLiveCorrectionWithoutFeedback"].contains(command)
            && index != commands.count - 1 {
            return "手動のZenz補正は最後に指定してください。"
        }
    }
    return nil
}

struct CommandDelayEdit: Identifiable {
    let id = UUID()
    let index: Int?
    let initial: Int
}

struct CommandSequenceDraft {
    var commands: [String]
    var selection: Int?
    var error: String? { sequenceOrderError(commands) }

    mutating func add(_ action: String) -> CommandDelayEdit? {
        if action == "Delay" { return commands.isEmpty ? nil : CommandDelayEdit(index: nil, initial: 700) }
        commands.append(contentsOf: action.components(separatedBy: "|"))
        return nil
    }

    mutating func setDelay(_ milliseconds: Int, for edit: CommandDelayEdit) {
        guard (0...5000).contains(milliseconds) else { return }
        let action = "Delay(\(milliseconds))"
        if let index = edit.index { commands[index] = action } else { commands.append(action) }
    }

    mutating func remove(_ index: Int) {
        commands.remove(at: index)
        selection = commands.isEmpty ? nil : min(index, commands.count - 1)
    }

    mutating func move(by offset: Int) {
        guard let index = selection, commands.indices.contains(index + offset) else { return }
        commands.swapAt(index, index + offset)
        selection = index + offset
    }

    mutating func activate(_ index: Int) -> CommandDelayEdit? {
        let command = commands[index]
        if command.hasPrefix("Delay(") {
            guard let milliseconds = Int(command.dropFirst(6).dropLast()) else { return nil }
            return CommandDelayEdit(index: index, initial: milliseconds)
        }
        remove(index)
        return nil
    }
}

private struct CommandDelayEditor: View {
    @State var milliseconds: Int
    let save: (Int) -> Void
    var body: some View {
        VStack {
            NumberRow("待機時間", $milliseconds, 0...5000, "ms")
            EditorFooter { save(milliseconds); return true }
        }.padding(18).frame(width: 310)
    }
}

struct CommandSequenceEditor: View {
    let commands: [String]
    let save: ([String]) -> Void
    @State private var draft: CommandSequenceDraft
    @State private var editingDelay: CommandDelayEdit?
    @State private var query = ""
    @State private var available: String?

    init(commands: [String], initial: [String], save: @escaping ([String]) -> Void) {
        self.commands = commands
        self.save = save
        _draft = State(initialValue: CommandSequenceDraft(commands: initial))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("コマンド列を編集").font(.title2.bold())
            HStack {
                VStack(alignment: .leading) {
                    TextField("操作名を検索", text: $query)
                    List(selection: $available) {
                        ForEach(([hiraganaCommit] + commands).filter { action in
                            let label = action == hiraganaCommit ? "ひらがなで確定" : keymapLabel(action)
                            return query.isEmpty || (label + action).localizedCaseInsensitiveContains(query)
                        }, id: \.self) { action in
                            Text(action == hiraganaCommit ? "ひらがなで確定" : keymapLabel(action))
                                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                .onTapGesture(count: 2) { editingDelay = draft.add(action) }.tag(action)
                                .accessibilityIdentifier(action)
                        }
                    }
                    Button("追加 →") {
                        if let available { editingDelay = draft.add(available) }
                    }.disabled(available == nil)
                }
                VStack(alignment: .leading) {
                    Text("実行する順序").font(.headline)
                    List(selection: $draft.selection) {
                        ForEach(draft.commands.indices, id: \.self) { index in
                            Text(keymapLabel(draft.commands[index]))
                                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                .onTapGesture(count: 2) {
                                    draft.selection = index
                                    editingDelay = draft.activate(index)
                                }.tag(index)
                        }
                    }
                    let index = draft.selection
                    HStack {
                        Button("上へ") { draft.move(by: -1) }.disabled((index ?? 0) < 1)
                        Button("下へ") { draft.move(by: 1) }
                            .disabled((index ?? draft.commands.count) + 1 >= draft.commands.count)
                        Button("削除") { if let index { draft.remove(index) } }.disabled(index == nil)
                        Button("クリア") { draft = CommandSequenceDraft(commands: []) }.disabled(draft.commands.isEmpty)
                    }
                    if let index, draft.commands.indices.contains(index), draft.commands[index].hasPrefix("Delay(") {
                        Button("待機時間を変更…") { editingDelay = draft.activate(index) }
                    }
                }
            }
            EditorFooter {
                if let error = draft.error { return editorError(error) }
                save(draft.commands)
                return true
            }
        }.padding(18).frame(width: 670, height: 400)
        .sheet(item: $editingDelay) { edit in
            CommandDelayEditor(milliseconds: edit.initial) { draft.setDelay($0, for: edit) }
        }
    }
}
