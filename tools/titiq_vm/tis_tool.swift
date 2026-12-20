// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
//
// A small Text Input Sources tool for the test VM (tools/titiq_vm). It is
// compiled on the host by run.zsh, copied into the VM and run there in the
// logged-in user's session (launchctl asuser), never on the host.
//
//   tis_tool list                 One line per input source: id, enabled,
//                                 selected, select-capable.
//   tis_tool current              The id of the selected keyboard source.
//   tis_tool register <bundle>    TISRegisterInputSource for an .app bundle.
//   tis_tool enable <id>          TISEnableInputSource.
//   tis_tool select <id>          TISSelectInputSource.
//
// Exit status: 0 on success, 1 when the id is not found or a call fails,
// 2 on a usage error.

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
  guard let sources = list as? [TISInputSource] else { fail("the list of input sources has another type") }
  return sources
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
case ("list", 1):
  for source in sources() {
    let id = property(source, kTISPropertyInputSourceID) as? String ?? "?"
    let state = property(source, kTISPropertyInputSourceIsEnabled) as? NSNumber
    let enabled = state.map { String($0.boolValue) } ?? "unknown"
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
