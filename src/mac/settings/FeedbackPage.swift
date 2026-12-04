// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI

private struct FeedbackEntry: Identifiable {
    let id = UUID()
    let data: [String: Any]
    var key: String { data["key"] as? String ?? "" }
    var value: String { data["value"] as? String ?? "" }
    var context: String { data["context"] as? String ?? "" }
    var blocked: Bool { data["blocked"] as? Bool ?? false }
    var excluded: Bool { data["excluded"] as? Bool ?? false }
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
}
struct FeedbackPage: View {
    @ObservedObject var store: SettingsStore
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [FeedbackEntry] = []
    @State private var selection: UUID?
    @State private var query = ""
    @State private var help = false
    private func reload() {
        entries = (store.client.feedback(store.values) as? [[String: Any]] ?? []).map(FeedbackEntry.init(data:))
        selection = nil
    }
    private func action(_ name: String, row: FeedbackEntry? = nil, file: URL? = nil) {
        if store.client.feedbackAction(name, row: row?.data ?? [:], path: file?.path ?? "") { reload() }
        else { editorError("学習データの操作を完了できませんでした。ファイルの形式とアクセス権を確認してください。") }
    }
    var body: some View {
        let visible = entries.filter { query.isEmpty || [$0.key,$0.value,$0.context].joined(separator: " ").localizedCaseInsensitiveContains(query) }
        let selected = visible.first { $0.id == selection }
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text("Zenz フィードバック学習データの管理").font(.title2.bold()); Spacer(); Button("詳しく…") { help = true } }
            TextField("読み・候補・文脈クラスを検索", text: $query)
            Table(visible, selection: $selection) {
                TableColumn("読み", value: \.key); TableColumn("候補", value: \.value); TableColumn("文脈クラス", value: \.context)
                TableColumn("採用") { Text(String($0.data["accepted"] as? Int ?? 0)) }.width(35)
                TableColumn("却下") { Text(String($0.data["rejected"] as? Int ?? 0)) }.width(35)
                TableColumn("拒否割合") { Text($0.blocked ? "–" : "\($0.data["rejectPercent"] as? Int ?? 0)%") }.width(55)
                TableColumn("状態", value: \.status)
                TableColumn("feedback適用") { Text($0.blocked ? "手動ブロック有効" : $0.excluded ? "対象外（記録のみ）" : "有効") }
            }
            HStack {
                Text("表示 \(visible.count) 件 / 全 \(entries.count) 件")
                if store.bool("use_zenz_auto_block_rejected_correction") {
                    Text("自動ブロック \(store.number("zenz_auto_block_reject_threshold")) 回・\(store.number("zenz_auto_block_minimum_reject_percentage"))% 以上")
                }
                if store.bool("use_zenz_feedback_min_key_length") { Text("自動feedback \(store.number("zenz_feedback_min_key_length")) 文字以上") }
            }.font(.caption).foregroundStyle(.secondary)
            HStack {
                Menu("読み込み") {
                    Button("追加…") { if let file = openFiles().first { action("append",file: file) } }
                    Button("置き換え…") { if let file = openFiles().first, confirmChange("学習データを置き換えますか？","置き換える") { action("replace",file: file) } }
                }.fixedSize()
                Button("書き出し…") { if let file = saveFile("zenz-feedback.tsv") { action("export",file: file) } }.disabled(entries.isEmpty)
                Button(selected?.blocked == true ? "ブロック済み" : "この補正をブロック…") {
                    if let selected, confirmChange("選択したZenz補正をブロックしますか？","ブロック") { action("block", row: selected) }
                }.disabled(selected == nil || selected?.blocked == true)
                Button("選択項目を削除…") { if let selected, confirmChange("選択した記録を削除しますか？","削除") { action("delete", row: selected) } }.disabled(selected == nil)
                Button("すべて削除…") { if confirmChange("フィードバック学習データをすべて削除しますか？","削除") { action("clear") } }.disabled(entries.isEmpty)
                Spacer(); Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.onAppear(perform: reload).sheet(isPresented: $help) { HelpPage(topic: "feedback") }
    }
}
