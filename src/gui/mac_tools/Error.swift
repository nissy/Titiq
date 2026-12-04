// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import ToolRuntime

@main enum ErrorDialog {
    @MainActor static func main() {
        let args = CommandLine.arguments
        let option = "--error_type"
        let argument = args.firstIndex(of: option).flatMap { index in
            args.indices.contains(index + 1) ? args[index + 1] : nil
        }
        let type = args.first(where: { $0.hasPrefix(option + "=") }).map { String($0.dropFirst(option.count + 1)) }
            ?? argument ?? ProcessInfo.processInfo.environment["FLAGS_error_type"]
        let messages = [
            "server_timeout": "変換エンジンが応答していません。使用中のアプリを再起動してください。",
            "server_broken_message": "互換性のない変換エンジンに接続しました。Macを再起動してください。問題が続く場合はMozcotを再インストールしてください。",
            "server_version_mismatch": "変換エンジンが更新されました。使用中のアプリを再起動してください。問題が続く場合はMacを再起動してください。",
            "server_shutdown": "変換エンジンが予期せず終了しました。エンジンを再起動しています。",
            "server_fatal": "変換エンジンを起動できません。Macを再起動してください。",
            "renderer_version_mismatch": "候補ウィンドウが更新されました。使用中のアプリを再起動してください。問題が続く場合はMacを再起動してください。",
            "renderer_fatal": "候補ウィンドウを起動できません。Macを再起動してください。"
        ]
        guard MKMayRunTool(), let message = type.flatMap({ messages[$0] }) else { return }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.finishLaunching()
        app.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Mozcot エラー"
        alert.informativeText = message
        let button = alert.addButton(withTitle: "OK")
        button.isEnabled = false
        alert.window.level = .floating
        let timer = Timer(timeInterval: 3, repeats: false) { _ in button.isEnabled = true }
        RunLoop.main.add(timer, forMode: .modalPanel)
        alert.runModal()
    }
}
