// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI
import ToolUI
import CostBridge

private struct CostRow: Identifiable {
    let id: Int
    let source, reading, word: String
    let cost, left, right, attributes: Int
    init?(_ id: Int, _ cells: [Any]) {
        guard cells.count == 7, let source = cells[0] as? String, let reading = cells[1] as? String,
              let word = cells[2] as? String, let cost = cells[3] as? Int, let left = cells[4] as? Int,
              let right = cells[5] as? Int, let attributes = cells[6] as? Int else { return nil }
        self.id = id; self.source = source; self.reading = reading; self.word = word
        self.cost = cost; self.left = left; self.right = right; self.attributes = attributes
    }
}
private struct CostView: View {
    @State private var reading = ""
    @State private var limit = 128
    @State private var rows: [CostRow] = []
    @State private var sort: [KeyPathComparator<CostRow>] = []
    @State private var selection: Set<Int> = []
    @State private var busy = false
    @State private var message = "起動中のMozcotサーバーの辞書を検索します。"
    private func search() {
        guard !busy, !reading.isEmpty else { return }
        busy = true; rows = []; selection = []; message = "検索中…"
        let key = reading, maximum = limit
        DispatchQueue.global(qos: .userInitiated).async {
            let result = MKLookupCosts(key, maximum)
            let data = (result["rows"] as? [[Any]] ?? []).enumerated().compactMap { CostRow($0.offset,$0.element) }
            var status = result["message"] as? String ?? (data.isEmpty ? "該当する単語はありません。" : "\(data.count) 件の辞書エントリ")
            if result["systemTruncated"] as? Bool == true { status += "　システム辞書は一部省略" }
            if result["userTruncated"] as? Bool == true { status += "　ユーザー辞書は一部省略" }
            let finalStatus = status
            DispatchQueue.main.async { rows = data.sorted(using: sort); message = finalStatus; busy = false }
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("読み（完全一致）")
                TextField("例：はし", text: $reading).onSubmit(search)
                Stepper("各辞書の最大件数  \(limit)", value: $limit, in: 1...256)
                Button("検索", action: search).keyboardShortcut(.defaultAction).disabled(reading.isEmpty)
            }.disabled(busy)
            Text(message).foregroundStyle(.secondary)
            Table(rows, selection: $selection, sortOrder: $sort) {
                TableColumn("辞書", value: \.source); TableColumn("読み", value: \.reading); TableColumn("表記", value: \.word)
                TableColumn("単語コスト", value: \.cost) { Text(String($0.cost)) }
                TableColumn("左文脈ID", value: \.left) { Text(String($0.left)) }
                TableColumn("右文脈ID", value: \.right) { Text(String($0.right)) }
                TableColumn("属性ビット", value: \.attributes) { Text(String($0.attributes)) }
            }.onChange(of: sort) { rows.sort(using: $0) }
            Text("単語コストは候補順位・総合スコアとは異なります。接続IDは品詞の名称とは異なります。").font(.caption)
        }.padding(16).frame(minWidth: 680, minHeight: 300)
    }
}
@main enum CostInspector {
    @MainActor static func main() {
        runTool("Mozcot 辞書コスト検索（読み取り専用）", size: CGSize(width: 960,height: 510)) { CostView() }
    }
}
