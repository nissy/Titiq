// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI
import ToolUI
import ToolRuntime

@main enum About {
    @MainActor static func main() {
        runTool("Titiq について", size: CGSize(width: 450, height: 270)) {
            VStack(spacing: 12) {
                HStack {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 50, height: 50)
                    VStack(alignment: .leading) { Text("Titiq").font(.title.bold()); Text(MKToolVersion()) }
                }
                VStack(spacing: 2) {
                    Text("© 2026 Titiq contributors.")
                    Text("Based on Mozkey by koyasi777 and Mozc.")
                    Text("Portions © 2010–2026 Google LLC.")
                }.font(.caption)
                HStack {
                    Link("製品情報", destination: URL(string: "https://github.com/nissy/titiq")!)
                    Link("問題を報告", destination: URL(string: "https://github.com/nissy/titiq/issues")!)
                }
                Link("オープンソースソフトウェアのクレジット", destination: Bundle.main.bundleURL
                    .deletingLastPathComponent().appendingPathComponent("credits_en.html"))
                Button("閉じる") { NSApp.terminate(nil) }.keyboardShortcut(.defaultAction)
            }.padding(20)
        }
    }
}
