// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
//
// A small Text Input Sources tool for the test VM (tools/titiq_vm). It is
// compiled on the host by run.zsh, copied into the VM and run there in the
// logged-in user's session (launchctl asuser), never on the host.
//
//   tis_tool prepare-221          Prepare System Events once in the disposable guest.
//   tis_tool check-221            Disposable guest only, no permission prompt.
//   tis_tool probe-221            One synthetic preflight, never a product pass.
//   tis_tool list                 One line per input source: id, enabled,
//                                 selected, select-capable.
//   tis_tool current              The id of the selected keyboard source.
//   tis_tool register <bundle>    TISRegisterInputSource for an .app bundle.
//   tis_tool enable <id>          TISEnableInputSource.
//   tis_tool select <id>          TISSelectInputSource.
//
// Exit status: 0 on success, 1 when the id is not found or a call fails,
// 2 on a usage error.

import AppKit
import Carbon
import Foundation

func property(_ source: TISInputSource, _ key: CFString) -> AnyObject? {
  guard let raw = TISGetInputSourceProperty(source, key) else { return nil }
  return Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
}

func flag(_ source: TISInputSource, _ key: CFString) -> Bool {
  (property(source, key) as? NSNumber)?.boolValue ?? false
}

func sources() -> [TISInputSource] {
  // includeAllInstalled: also the sources that are not enabled yet.
  let list = TISCreateInputSourceList(nil, true).takeRetainedValue()
  return (list as NSArray).map { $0 as! TISInputSource }  // swiftlint:disable:this force_cast
}

func find(_ id: String) -> TISInputSource? {
  sources().first { property($0, kTISPropertyInputSourceID) as? String == id }
}

func fail(_ message: String, _ status: Int32 = 1) -> Never {
  FileHandle.standardError.write(Data("tis_tool: \(message)\n".utf8))
  exit(status)
}

func check(_ status: OSStatus, _ what: String) {
  if status != noErr { fail("\(what) failed: \(status)") }
}

let args = CommandLine.arguments.dropFirst()
switch (args.first, args.count) {
case ("prepare-221", 1), ("check-221", 1), ("probe-221", 1):
  let preparing = args.first == "prepare-221"
  Probe221.requireGuest(preparing: preparing)
  Probe221.requireAccess(preparing: preparing)
  if args.first == "probe-221" { print(Probe221.run()) }
case ("list", 1):
  for source in sources() {
    let id = property(source, kTISPropertyInputSourceID) as? String ?? "?"
    let enabled = flag(source, kTISPropertyInputSourceIsEnabled)
    let selected = flag(source, kTISPropertyInputSourceIsSelected)
    let selectable = flag(source, kTISPropertyInputSourceIsSelectCapable)
    print("\(id) enabled=\(enabled) selected=\(selected) selectable=\(selectable)")
  }
case ("current", 1):
  let source = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
  print(property(source, kTISPropertyInputSourceID) as? String ?? "?")
case ("register", 2):
  let url = URL(fileURLWithPath: args.last!) as CFURL
  check(TISRegisterInputSource(url), "TISRegisterInputSource")
case ("enable", 2):
  guard let source = find(args.last!) else { fail("not found: \(args.last!)") }
  check(TISEnableInputSource(source), "TISEnableInputSource")
case ("select", 2):
  guard let source = find(args.last!) else { fail("not found: \(args.last!)") }
  check(TISSelectInputSource(source), "TISSelectInputSource")
default:
  fail("usage: tis_tool list | current | register <bundle> | enable <id> | select <id>", 2)
}

private enum Probe221 {
  static let root = "/Users/admin/titiq_vm"
  static let document = "file://" + root + "/diagnostic-221/QAProof.txt"
  static let hiragana = "io.github.nissy.inputmethod.Titiq.base"
  static let editor = "com.apple.TextEdit"
  static let system = AXUIElementCreateSystemWide()

  enum Stop: String { case guest, ax, secure, missing, target, denied, consent, other }

  static func stop(_ reason: Stop, preparing: Bool) -> Never {
    if preparing { print(reason.rawValue) }
    exit(4)
  }

  static func requireGuest(preparing: Bool) {
    let env = ProcessInfo.processInfo.environment
    var model = [CChar](repeating: 0, count: 128)
    var count = model.count
    guard env["SSH_CONNECTION"]?.isEmpty == false, env["TITIQ_DIAG_221"] == "4",
          env["TITIQ_VM_OUT"] == root + "/out", NSUserName() == "admin",
          NSHomeDirectory() == "/Users/admin", FileManager.default.currentDirectoryPath == root + "/in",
          sysctlbyname("hw.model", &model, &count, nil, 0) == 0, count < model.count,
          String(cString: model).hasPrefix("VirtualMac") else { stop(.guest, preparing: preparing) }
  }

  static let eventsID = "com.apple.systemevents"
  static let eventsPath = "/System/Library/CoreServices/System Events.app"
  static let preparation = root + "/diagnostic-221/events"
  static let marker = URL(fileURLWithPath: preparation + "/identity")

  static func localAccess(preparing: Bool) {
    guard AXIsProcessTrusted() else { stop(.ax, preparing: preparing) }
    guard !IsSecureEventInputEnabled() else { stop(.secure, preparing: preparing) }
  }

  static func eventsApp(preparing: Bool) -> NSRunningApplication? {
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: eventsID)
    guard let app = apps.first else { return nil }
    guard apps.count == 1, app.bundleIdentifier == eventsID, app.processIdentifier > 0,
          app.bundleURL?.path == eventsPath, !app.isTerminated,
          app.executableURL?.path == eventsPath + "/Contents/MacOS/System Events"
    else { stop(.target, preparing: preparing) }
    return app
  }

  static func preparedEvents(_ existing: NSRunningApplication?) -> NSRunningApplication {
    let deadline = ProcessInfo.processInfo.systemUptime + 8
    var launcher: Process?
    guard mkdir(preparation, 0o700) == 0 else { stop(.target, preparing: true) }
    if existing == nil {
      let open = Process()
      open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
      open.arguments = ["-g", eventsPath]
      open.standardOutput = FileHandle.nullDevice
      open.standardError = FileHandle.nullDevice
      do { try open.run() } catch { stop(.missing, preparing: true) }
      launcher = open
    }
    var first = existing
    repeat {
      localAccess(preparing: true)
      let app = eventsApp(preparing: true)
      if let first {
        guard let app, first.isEqual(app), !first.isTerminated else { stop(.target, preparing: true) }
      } else { first = app }
      if let launcher, !launcher.isRunning {
        guard launcher.terminationReason == .exit, launcher.terminationStatus == 0
        else { stop(.missing, preparing: true) }
      }
      if let app, app.isFinishedLaunching, launcher?.isRunning != true { return app }
      RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
    } while ProcessInfo.processInfo.systemUptime < deadline
    if let launcher, launcher.isRunning { launcher.terminate() }
    stop(.missing, preparing: true)
  }

  static func requireAccess(preparing: Bool = false) {
    localAccess(preparing: preparing)
    let existing = eventsApp(preparing: preparing)
    guard let app = preparing ? preparedEvents(existing) : existing, app.isFinishedLaunching,
          let launched = app.launchDate else { stop(.missing, preparing: preparing) }
    let identity = Data("\(app.processIdentifier) \(launched.timeIntervalSinceReferenceDate.bitPattern)".utf8)
    if !preparing {
      guard (try? Data(contentsOf: marker)) == identity else { exit(4) }
    }
    let target = NSAppleEventDescriptor(processIdentifier: app.processIdentifier)
    switch AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false) {
    case noErr: break
    case OSStatus(procNotFound): stop(.missing, preparing: preparing)
    case OSStatus(errAEEventNotPermitted): stop(.denied, preparing: preparing)
    case OSStatus(errAEEventWouldRequireUserConsent): stop(.consent, preparing: preparing)
    default: stop(.other, preparing: preparing)
    }
    localAccess(preparing: preparing)
    guard let current = eventsApp(preparing: preparing), app.isEqual(current),
          !app.isTerminated, current.isFinishedLaunching, current.launchDate == launched
    else { stop(.target, preparing: preparing) }
    if preparing {
      do { try identity.write(to: marker, options: .withoutOverwriting) }
      catch { stop(.other, preparing: true) }
      print(existing == nil ? "started" : "running")
    }
  }

  static func read(_ element: AXUIElement, _ key: String) -> CFTypeRef {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success,
          let result else { exit(4) }
    return result
  }

  static func element(_ value: CFTypeRef) -> AXUIElement {
    guard CFGetTypeID(value) == AXUIElementGetTypeID() else { exit(4) }
    return value as! AXUIElement
  }

  static func children(_ parent: AXUIElement, _ key: String = "AXChildren") -> [AXUIElement] {
    guard let values = read(parent, key) as? [AnyObject] else { exit(4) }
    return values.map { element($0) }
  }

  static func role(_ item: AXUIElement) -> String {
    guard let result = read(item, "AXRole") as? String else { exit(4) }
    return result
  }

  static func only(_ values: [AXUIElement]) -> AXUIElement {
    guard values.count == 1 else { exit(4) }
    return values[0]
  }

  static func safeSession() {
    requireAccess()
    for app in NSWorkspace.shared.runningApplications {
      if app.bundleIdentifier == "com.apple.SecurityAgent" || app.executableURL?.lastPathComponent == "SecurityAgent" {
        guard !app.isActive, children(AXUIElementCreateApplication(app.processIdentifier), "AXWindows").isEmpty
        else { exit(4) }
      } else if app.bundleIdentifier == "com.apple.systempreferences" {
        for window in children(AXUIElementCreateApplication(app.processIdentifier), "AXWindows") {
          guard read(window, "AXSubrole") as? String == "AXStandardWindow",
                !children(window).contains(where: { role($0) == "AXSheet" }) else { exit(4) }
        }
      }
    }
  }

  static func waitForFront(_ id: String) -> NSRunningApplication {
    let deadline = ProcessInfo.processInfo.systemUptime + 6
    repeat {
      safeSession()
      if let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == id,
         front.isActive {
        if id != editor || !children(AXUIElementCreateApplication(front.processIdentifier), "AXWindows").isEmpty {
          return front
        }
      }
      RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
    } while ProcessInfo.processInfo.systemUptime < deadline
    exit(4)
  }

  struct Target {
    let app: NSRunningApplication
    let window: AXUIElement
    let area: AXUIElement

    init(_ app: NSRunningApplication) {
      self.app = app
      let process = AXUIElementCreateApplication(app.processIdentifier)
      window = only(children(process, "AXWindows"))
      area = Self.editorArea(window)
      validate()
    }

    static func editorArea(_ window: AXUIElement) -> AXUIElement {
      let scroll = only(children(window).filter { role($0) == "AXScrollArea" })
      return only(children(scroll).filter { role($0) == "AXTextArea" })
    }

    func validate() {
      safeSession()
      let process = AXUIElementCreateApplication(app.processIdentifier)
      guard !app.isTerminated, app.isActive, app.bundleIdentifier == editor,
            NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
            CFEqual(element(read(system, "AXFocusedApplication")), process),
            CFEqual(only(children(process, "AXWindows")), window),
            CFEqual(element(read(process, "AXFocusedWindow")), window),
            role(window) == "AXWindow", read(window, "AXSubrole") as? String == "AXStandardWindow",
            read(window, "AXDocument") as? String == document,
            !children(window).contains(where: { role($0) == "AXSheet" }),
            CFEqual(Self.editorArea(window), area), read(area, "AXEnabled") as? Bool == true,
            read(area, "AXFocused") as? Bool == true,
            CFEqual(element(read(area, "AXWindow")), window),
            CFEqual(element(read(process, "AXFocusedUIElement")), area),
            CFEqual(element(read(system, "AXFocusedUIElement")), area),
            !IsSecureEventInputEnabled() else { exit(4) }
    }

    func check() {
      let source = uniqueSource()
      guard flag(source, kTISPropertyInputSourceIsSelected),
            let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
            property(current, kTISPropertyInputSourceID) as? String == hiragana else { exit(4) }
      validate()
    }

    func sample() -> String {
      check()
      guard let text = read(area, "AXValue") as? String else { exit(4) }
      check()
      if text.isEmpty { return "empty" }
      if text.utf8.elementsEqual("にほん".utf8) { return "match" }
      if text.utf8.elementsEqual("nihonn".utf8) { return "mismatch" }
      return "unknown"
    }
  }

  static func uniqueSource() -> TISInputSource {
    let matches = sources().filter { property($0, kTISPropertyInputSourceID) as? String == hiragana }
    guard matches.count == 1, flag(matches[0], kTISPropertyInputSourceIsEnabled),
          flag(matches[0], kTISPropertyInputSourceIsSelectCapable) else { exit(4) }
    return matches[0]
  }

  static func activate(_ id: String) {
    safeSession()
    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    open.arguments = ["-b", id]
    open.standardOutput = FileHandle.nullDevice
    open.standardError = FileHandle.nullDevice
    do { try open.run() } catch { exit(4) }
    open.waitUntilExit()
    guard open.terminationReason == .exit, open.terminationStatus == 0 else { exit(4) }
    _ = waitForFront(id)
  }
}

private extension Probe221 {
  static func run() -> String {
    let marker = root + "/diagnostic-221/probe"
    guard mkdir(marker, 0o700) == 0 else { exit(4) }
    let target = Target(waitForFront(editor))
    guard TISSelectInputSource(uniqueSource()) == noErr else { exit(4) }
    target.validate()
    activate("com.apple.finder")
    activate(editor)
    for (index, key) in [104, 45, 34, 4, 31, 45, 45].enumerated() {
      if index < 2 && target.sample() != "empty" { exit(4) }
      guard let command = NSAppleScript(source: "tell application \"System Events\" to key code \(key)"),
            command.compileAndReturnError(nil) else { exit(4) }
      var error: NSDictionary?
      target.check()
      command.executeAndReturnError(&error)
      guard error == nil else { exit(4) }
      target.check()
    }
    return observe(target)
  }

  static func observe(_ target: Target) -> String {
    let deadline = ProcessInfo.processInfo.systemUptime + 3
    var previous: String?
    var sawLatin = false
    var sawJapanese = false
    var continuousLatin = true
    repeat {
      let result = target.sample()
      if result == "mismatch" {
        if sawJapanese { return "unknown" }
        sawLatin = true
      } else if sawLatin {
        continuousLatin = false
      }
      if result == "match" { sawJapanese = true }
      if ProcessInfo.processInfo.systemUptime >= deadline {
        guard previous == result else { return "unknown" }
        if result == "match" { return sawLatin ? "delayed" : "match" }
        if result == "mismatch" && continuousLatin { return "mismatch" }
        return "unknown"
      }
      previous = result
      RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
    } while true
  }
}
