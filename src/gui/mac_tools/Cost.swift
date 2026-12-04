// SPDX-License-Identifier: BSD-3-Clause
import AppKit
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
private struct CostWindow: NSViewRepresentable {
    let canClose: () -> Bool

    final class Observer: NSView, NSWindowDelegate {
        var canClose: () -> Bool = { true }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if window?.delegate === self { window?.delegate = nil }
            super.viewWillMove(toWindow: newWindow)
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.delegate = self
        }
        func windowShouldClose(_ sender: NSWindow) -> Bool { canClose() }
    }
    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) { view.canClose = canClose }
}

private struct CostView: View {
    @State private var reading = ""
    @State private var limit = 128
    @State private var rows: [CostRow] = []
    @State private var sort: [KeyPathComparator<CostRow>] = []
    @State private var selection: Set<Int> = []
    @State private var busy = false
    @State private var message = "実行中のMozcotサーバーを検索します。接続できなくてもサーバーの起動・再起動は行いません。"
    private func search() {
        guard !busy else { return }
        rows = []
        selection = []
        guard MKValidCostReading(reading, limit) else {
            message = "読みを確認してください。UTF-8で1～300バイト、件数上限は1～256です。"
            return
        }
        busy = true
        message = "検索しています…"
        let key = reading, maximum = limit
        DispatchQueue.global(qos: .userInitiated).async {
            let result = MKLookupCosts(key, maximum)
            let data = (result["rows"] as? [[Any]] ?? []).enumerated().compactMap { CostRow($0.offset, $0.element) }
            var status = result["message"] as? String ?? (data.isEmpty ? "該当する辞書エントリはありません。" :
                "\(data.count)件の辞書エントリを取得しました（辞書格納順。見出しをクリックするとソート可能）。")
            let system = result["systemTruncated"] as? Bool == true
            let user = result["userTruncated"] as? Bool == true
            if system || user {
                let systemStatus = system ? "省略あり" : "省略なし"
                let userStatus = user ? "省略あり" : "省略なし"
                status += " 注意：上限または応答サイズ制限により一部省略されています（システム:\(systemStatus)、ユーザー:\(userStatus)）。"
            }
            let finalStatus = status
            DispatchQueue.main.async { rows = data.sorted(using: sort); message = finalStatus; busy = false }
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("読み（完全一致）")
                TextField("例：はし（表記の自動変換は行いません）", text: $reading).onSubmit(search)
                Text("各辞書の最大件数")
                TextField("件数", value: Binding(get: { limit }, set: { limit = min(256, max(1, $0)) }),
                          format: .number.grouping(.never))
                    .frame(width: 44).accessibilityLabel("各辞書の最大件数")
                Stepper("各辞書の最大件数", value: $limit, in: 1...256).labelsHidden()
                Button("検索", action: search).keyboardShortcut(.defaultAction)
            }.disabled(busy)
            Text(message).foregroundStyle(.secondary)
            Table(rows, selection: $selection, sortOrder: $sort) {
                TableColumn("辞書", value: \.source)
                TableColumn("読み", value: \.reading)
                TableColumn("表記", value: \.word)
                TableColumn("単語コスト", value: \.cost) { Text(String($0.cost)) }
                TableColumn("左文脈ID", value: \.left) { Text(String($0.left)) }
                TableColumn("右文脈ID", value: \.right) { Text(String($0.right)) }
                TableColumn("属性ビット", value: \.attributes) { Text(String($0.attributes)) }
            }.onChange(of: sort) { rows.sort(using: $0) }
            Text("単語コストは候補順位や総合変換スコアを示しません。接続IDは品詞名ではありません。編集・保存はできません。").font(.caption)
        }.padding(16).frame(minWidth: 680, minHeight: 300)
        .background(CostWindow {
            if busy { message = "検索の完了後に閉じられます。" }
            return !busy
        })
    }
}
@main enum CostInspector {
    @MainActor static func main() {
        runTool("Mozcot 辞書コスト検索（読み取り専用）", size: CGSize(width: 960, height: 510)) { CostView() }
    }
}
