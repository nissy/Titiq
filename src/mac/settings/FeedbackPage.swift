// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI
import UniformTypeIdentifiers

private struct FeedbackEntry: Identifiable {
    let id = UUID()
    let data: [String: Any]
    var key: String { data["key"] as? String ?? "" }
    var value: String { data["value"] as? String ?? "" }
    var context: String { data["context"] as? String ?? "" }
    var blocked: Bool { data["blocked"] as? Bool ?? false }
    /// What the user did with a continuation offered after a commit: the committed text and the
    /// continuation, not a reading and a correction. The length limit for readings does not apply.
    var continuation: Bool { context == "continuation" }
    var contextLabel: String { continuation ? "続きの予測" : context }
    var excluded: Bool { !continuation && data["excluded"] as? Bool ?? false }
    var status: String {
        if excluded && data["automatic"] as? Bool == true { return "自動ブロック条件成立" }
        switch data["reason"] as? String {
        case "feedback_preferred": return "優先スコアあり"
        case "feedback_hard_rejected": return "手動ブロック中"
        case "feedback_auto_blocked": return "自動ブロック中"
        case "feedback_reject_count_dominant": return "却下数優勢"
        case "feedback_rejected", "feedback_downgraded": return "却下スコアあり"
        default: return "中立"
        }
    }
    var application: String {
        blocked ? "手動ブロック有効" : excluded ? "対象外（記録のみ）" : "有効"
    }
    var details: String {
        continuation ? "確定した文: \(key)\n続き: \(value)\n種類: \(contextLabel)"
            : "読み: \(key)\n候補: \(value)\n文脈クラス: \(context)"
    }
}

private struct FeedbackPolicy {
    let limitLength: Bool
    let minimumLength: Int
    let autoBlock: Bool
    let rejectCount: Int
    let rejectPercent: Int

    init(_ store: SettingsStore) {
        // The Qt dialog uses the parent editor's baseline, even with pending edits.
        limitLength = store.baselineNumber("use_zenz_feedback_min_key_length") != 0
        minimumLength = min(20, max(1, store.baselineNumber("zenz_feedback_min_key_length")))
        autoBlock = store.baselineNumber("use_zenz_auto_block_rejected_correction") != 0
        rejectCount = Int(Int32(truncatingIfNeeded: store.baselineNumber("zenz_auto_block_reject_threshold")))
        rejectPercent = Int(Int32(truncatingIfNeeded:
            store.baselineNumber("zenz_auto_block_minimum_reject_percentage")))
    }
    var values: [String: Any] {
        ["use_zenz_feedback_min_key_length": limitLength, "zenz_feedback_min_key_length": minimumLength,
         "use_zenz_auto_block_rejected_correction": autoBlock, "zenz_auto_block_reject_threshold": rejectCount,
         "zenz_auto_block_minimum_reject_percentage": rejectPercent]
    }
    var summary: String {
        let block = autoBlock ? "自動ブロック条件 最低拒否 \(rejectCount) 回 / \(rejectPercent) %" : "自動ブロック OFF"
        let length = limitLength ? "自動feedback \(minimumLength)文字以上" : "読み文字数制限 OFF"
        return "\(block) / \(length)"
    }
}

private final class FeedbackFileFilter: NSPopUpButton {
    weak var panel: NSSavePanel?
    init(panel: NSSavePanel) {
        self.panel = panel
        super.init(frame: .zero, pullsDown: false)
        addItems(withTitles: ["TSV ファイル (*.tsv)", "すべてのファイル (*)"])
        target = self
        action = #selector(updateFilter)
        sizeToFit()
        updateFilter()
    }
    required init?(coder: NSCoder) { nil }
    @objc private func updateFilter() {
        panel?.allowedContentTypes = indexOfSelectedItem == 0 ? [.tabSeparatedText] : []
    }
}

// SwiftUI's String binding coalesces canonically equivalent edits (e.g. ば and
// は + combining dakuten). The feedback store and the Qt search distinguish them.
private struct FeedbackSearchField: NSViewRepresentable {
    let text: String
    let changed: (String) -> Void

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var changed: (String) -> Void
        init(_ changed: @escaping (String) -> Void) { self.changed = changed }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            changed(field.stringValue)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(changed) }
    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = "読み、候補、文脈クラスで絞り込み"
        field.setAccessibilityLabel("検索")
        field.stringValue = text
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }
    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.changed = changed
    }
}

struct FeedbackPage: View {
    @ObservedObject var store: SettingsStore
    var chooseFile: (NSSavePanel) -> URL? = { panel in panel.runModal() == .OK ? panel.url : nil }
    @Environment(\.dismiss) private var dismiss
    @State private var visible: [FeedbackEntry] = []
    @State private var total = 0
    @State private var selection: UUID?
    @State private var queryBytes = Data()
    @State private var help = false
    private var query: String { decodeTableBytes(queryBytes) ?? "" }

    private func reload(matching filter: String) {
        let rows = (store.client.feedback(FeedbackPolicy(store).values) as? [[String: Any]] ?? [])
            .map(FeedbackEntry.init(data:))
        total = rows.count
        selection = nil
        if filter.isEmpty {
            visible = rows
            return
        }
        // QString matches case-insensitively one scalar at a time. A literal ICU
        // character class per scalar avoids normalization and expansions like ß → ss.
        let pattern = filter.unicodeScalars.map { "[\\x{" + String($0.value, radix: 16) + "}]" }.joined()
        let expression = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)
        visible = rows.filter { row in
            [row.key, row.value, row.contextLabel].contains { field in
                expression?.firstMatch(in: field, range: NSRange(field.startIndex..., in: field)) != nil
            }
        }
    }

    @discardableResult
    private func message(_ title: String, _ detail: String = "", buttons: [String] = ["OK"],
                         style: NSAlert.Style = .informational) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = detail
        for label in buttons { alert.addButton(withTitle: label) }
        guard let cancel = alert.buttons.first(where: { $0.title == "キャンセル" }) else {
            return alert.runModal()
        }
        if cancel !== alert.buttons.first {
            cancel.keyEquivalent = "\u{1b}"
            return alert.runModal()
        }
        // AppKit permits only one key equivalent per button. Keep Return as
        // the safe default and let Escape dismiss this confirmation as well.
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window === alert.window, event.keyCode == 53 else { return event }
            cancel.performClick(nil)
            return nil
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        return alert.runModal()
    }

    private func perform(_ action: String, row: FeedbackEntry? = nil, file: URL? = nil,
                         failure: String, success: String? = nil) {
        guard store.client.feedbackAction(action, row: row?.data ?? [:], path: file?.path ?? "") else {
            message(failure, style: .critical)
            return
        }
        if action != "export" { reload(matching: query) }
        if let success { message(success) }
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.message = "フィードバック学習データをインポート"
        panel.accessoryView = FeedbackFileFilter(panel: panel)
        panel.isAccessoryViewDisclosed = true
        guard let file = chooseFile(panel) else { return }
        let choice = message("フィードバック学習データをインポートします。",
                             "既存のフィードバック学習データに追加しますか？\n「置き換え」を選ぶと既存データを削除してから取り込みます。",
                             buttons: ["追加", "置き換え", "キャンセル"])
        let action: String
        switch choice {
        case .alertFirstButtonReturn: action = "append"
        case .alertSecondButtonReturn: action = "replace"
        default: return
        }
        perform(action, file: file, failure: "フィードバック学習データをインポートできませんでした。\nファイル形式が壊れているか、未対応の行が含まれています。",
                success: "フィードバック学習データをインポートしました。")
    }

    private func exportFile() {
        let panel = NSSavePanel()
        panel.message = "フィードバック学習データをエクスポート"
        panel.nameFieldStringValue = "zenz_feedback.tsv"
        panel.accessoryView = FeedbackFileFilter(panel: panel)
        guard let file = chooseFile(panel) else { return }
        perform("export", file: file, failure: "フィードバック学習データをエクスポートできませんでした。",
                success: "フィードバック学習データをエクスポートしました。")
    }

    var body: some View {
        let selected = visible.first { $0.id == selection }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Zenz フィードバック学習データの管理").font(.title2.bold())
                Spacer()
                Button("詳しく…") { help = true }
                    .help("状態ラベル、フィードバック学習の記録条件、通常の変換履歴との違いを表示します")
            }
            Text("Zenz 補正の採用・却下・手動ブロックの記録を管理します。記録は次回以降の候補順位や自動ブロックの判定に使われます。Mozc の通常変換履歴とは別に保存されています。")
            FeedbackSearchField(text: query) { text in
                let bytes = Data(text.utf8)
                guard bytes != queryBytes else { return }
                queryBytes = bytes
                reload(matching: text)
            }
            Table(visible, selection: $selection) {
                TableColumn("読み") { row in
                    Text(row.key).help(row.excluded ? "短い読みのため自動 feedback 適用対象外。記録・集計は継続します。" : row.key)
                }
                TableColumn("候補", value: \.value)
                TableColumn("文脈クラス", value: \.contextLabel)
                TableColumn("採用") { Text(String($0.data["accepted"] as? Int ?? 0)) }.width(35)
                TableColumn("却下") { Text(String($0.data["rejected"] as? Int ?? 0)) }.width(35)
                TableColumn("拒否割合") { Text($0.blocked ? "-" : "\($0.data["rejectPercent"] as? Int ?? 0) %") }.width(65)
                TableColumn("状態", value: \.status)
                TableColumn("feedback適用", value: \.application)
            }
            Text("表示 \(visible.count) 件 / 全 \(total) 件 / \(FeedbackPolicy(store).summary)")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("インポート…", action: importFile)
                Button("エクスポート…", action: exportFile).disabled(total == 0)
                Button(selected?.blocked == true ? "ブロック済み" : "この補正をブロック") {
                    guard let selected, !selected.blocked else { return }
                    let detail = "同じ読みと候補の組み合わせは、今後の Zenz 補正や候補順位に使われにくくなります。\n"
                        + "解除する場合はこの学習エントリを削除して、必要に応じて再学習してください。\n\n" + selected.details
                    if message("選択した Zenz 補正をブロックしますか？", detail,
                               buttons: ["キャンセル", "ブロック"], style: .warning) == .alertSecondButtonReturn {
                        perform("block", row: selected, failure: "Zenz 補正のブロックを保存できませんでした。",
                                success: "選択した Zenz 補正をブロックしました。")
                    }
                }.disabled(selected == nil || selected?.blocked == true)
                    .help(selected?.blocked == true
                          ? "この Zenz 補正はすでにブロックされています。解除する場合は「選択項目を削除」を使用します"
                          : "選択した Zenz 補正を今後の補正や候補順位に使われにくくします")
                Button("選択項目を削除") {
                    if let selected, message("選択したフィードバック学習エントリを削除しますか？", selected.details,
                                             buttons: ["キャンセル", "削除"], style: .warning) == .alertSecondButtonReturn {
                        perform("delete", row: selected, failure: "フィードバック学習エントリを削除できませんでした。")
                    }
                }.disabled(selected == nil)
                Button("すべて削除") {
                    if message("フィードバック学習データをすべて削除しますか？", "この操作は元に戻せません。\nMozc の通常変換履歴に追加学習した内容は削除されません。",
                               buttons: ["キャンセル", "すべて削除"], style: .warning) == .alertSecondButtonReturn {
                        perform("clear", failure: "フィードバック学習データを削除できませんでした。")
                    }
                }.disabled(total == 0)
                Spacer()
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.onAppear { reload(matching: query) }.sheet(isPresented: $help) { HelpPage(topic: "feedback") }
    }
}
