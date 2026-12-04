// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI
import ToolUI

// The Mac installer normally handles activation in ActivatePane. Keep the
// standalone post-install target usable for callers that launch it directly.
@main enum PostInstall {
    @MainActor static func main() {
        runTool("Mozcot 入力ソース", size: CGSize(width: 420, height: 150)) {
            VStack(alignment: .leading, spacing: 16) {
                Text("キーボード設定の「入力ソース」でMozcotを選択できます。")
                HStack {
                    Link("キーボード設定を開く",
                         destination: URL(string: "x-apple.systempreferences:com.apple.preference.keyboard")!)
                    Spacer()
                    Button("閉じる") { NSApp.terminate(nil) }.keyboardShortcut(.defaultAction)
                }
            }.padding(20)
        }
    }
}
