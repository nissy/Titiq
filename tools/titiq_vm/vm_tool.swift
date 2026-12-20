// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
//
// What AppleScript cannot do, for the scenes of #297: compiled on the host,
// run only in the test VM.
//   vm_tool hold <seconds>       Keeps secure input on from a process without
//                                a window, then lets it go (#285).
//   vm_tool field                A window with a password field, focused, and
//                                a plain one; ends with the application.
//   vm_tool windows <owner>      "<x> <y> <width> <height> <layer>" of each
//                                window of that process on the screen.
//   vm_tool down|drag|up <x> <y> One event of the left button (#238).
import AppKit
import Carbon

var size = 0
sysctlbyname("hw.model", nil, &size, nil, 0)
var model = [UInt8](repeating: 0, count: size)
sysctlbyname("hw.model", &model, &size, nil, 0)
guard String(bytes: model, encoding: .utf8)?.hasPrefix("VirtualMac") == true else { exit(3) }  // Never on a Mac in use.

let args = Array(CommandLine.arguments.dropFirst())
func mouse(_ type: CGEventType) -> Never {
    guard args.count == 3, let left = Double(args[1]), let top = Double(args[2]),
          let event = CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: type,
                              mouseCursorPosition: CGPoint(x: left, y: top), mouseButton: .left) else { exit(2) }
    event.setIntegerValueField(.mouseEventClickState, value: 1)
    event.post(tap: .cghidEventTap)
    Thread.sleep(forTimeInterval: 0.1)
    exit(0)
}
switch args.first {
case "hold":
    guard let seconds = args.last.flatMap(Double.init) else { exit(2) }
    guard EnableSecureEventInput() == noErr else { exit(1) }
    Thread.sleep(forTimeInterval: seconds)
    DisableSecureEventInput()
case "windows":
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    for window in list where window[kCGWindowOwnerName as String] as? String == args.last {
        guard let bounds = window[kCGWindowBounds as String] as? [String: Double],
              let layer = window[kCGWindowLayer as String] as? Int else { continue }
        print(Int(bounds["X"]!), Int(bounds["Y"]!), Int(bounds["Width"]!), Int(bounds["Height"]!), layer)
    }
case "down": mouse(.leftMouseDown)
case "drag": mouse(.leftMouseDragged)
case "up": mouse(.leftMouseUp)
case "field":
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let window = NSWindow(contentRect: NSRect(x: 200, y: 400, width: 500, height: 160),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.title = "QASecureNative"
    let password = NSSecureTextField(frame: NSRect(x: 20, y: 100, width: 460, height: 28))
    let plain = NSTextField(frame: NSRect(x: 20, y: 40, width: 460, height: 28))
    window.contentView?.addSubview(password)
    window.contentView?.addSubview(plain)
    password.nextKeyView = plain
    plain.nextKeyView = password
    window.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
    window.makeFirstResponder(password)
    app.run()
default: exit(2)
}
