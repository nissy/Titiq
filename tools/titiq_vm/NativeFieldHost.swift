// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
//
// Manual, separately supervised guest tool, not an IME or a test driver.
// Build with -parse-as-library -D TITIQ_VERIFY_NATIVE_FIELD and
// -import-objc-header tools/titiq_vm/NativeFieldGuest.h.
// No key injection, source changes, file output or assertion about the IMK
// sender. Even a complete local trace exits unavailable: owner/session proof
// and verification of the actual inputs belong to an independent harness.

#if !TITIQ_VERIFY_NATIVE_FIELD
#error("This test-owned field is only for the disposable verification guest")
#endif

import AppKit
import Carbon

private let candidate = "io.github.nissy.inputmethod.Titiq.SwiftCandidateDev.base"

// Tripwires against accidentally opening a window on the build machine.
// These do not authenticate a guest. The supervisor must verify the clone.
private func isGuestInvocation() -> Bool {
  let environment = ProcessInfo.processInfo.environment
  let directory = NSHomeDirectory() + "/titiq_vm"
  guard CommandLine.arguments.dropFirst().elementsEqual(["--observe-owned-field"]),
        getuid() != 0, getuid() == geteuid(), environment["TITIQ_VM_PASS"] == "1",
        environment["TITIQ_VM_OUT"] == directory + "/out",
        Bundle.main.executableURL?.resolvingSymlinksInPath().path == directory + "/in/native_field_host"
  else { return false }
  return TQNativeFieldIsVirtualMac()
}

@available(macOS 14.0, *)
@MainActor
private final class OwnedField: NSTextView {
  // No second epoch: losing focus, the context or the selected source ends
  // the trace. Reacquiring the same field cannot revive an earlier edit.
  private enum Phase { case starting, blank, armed, marking, marked, inserting, inserted, ended }
  private var phase = Phase.starting
  private weak var owner: NSWindow?
  private var context: NSTextInputContext?
  private var storage: NSTextStorage?
  private var originalSource: NSTextInputSourceIdentifier?
  private var revision = 0  // At most one character-edit notification per reflected callback.
  private var sawGeometry = false

  private func emit(_ event: StaticString) {
    let row = "native_field event=\(event) epoch=1 revision=\(revision) geometry=\(sawGeometry ? 1 : 0)\n"
    FileHandle.standardOutput.write(Data(row.utf8))
  }

  private func finish(_ event: StaticString) {
    guard phase != .ended else { return }
    phase = .ended
    emit(event)
    DispatchQueue.main.async { exit(EX_UNAVAILABLE) }
  }

  func stopObserving() { finish("hold") }

  @objc private func focusLost(_ notification: Notification) { stopObserving() }

  private func focused() -> Bool {
    guard let owner, let context, let storage, NSApp.isActive, owner.isKeyWindow,
          NSApp.keyWindow === owner, NSApp.mainWindow === owner, window === owner,
          owner.contentView === self, owner.firstResponder === self, textStorage === storage,
          inputContext === context, NSTextInputContext.current === context,
          context.client === self, !IsSecureEventInputEnabled() else { return false }
    return phase != .ended
  }

  private func empty() -> Bool {
    storage?.length == 0 && !hasMarkedText() && selectedRange() == NSRange(location: 0, length: 0)
  }

  private func usesCandidate() -> Bool {
    focused() && context?.selectedKeyboardInputSource == candidate && phase != .ended
  }

  private func reflected(mark: Bool) -> Bool {
    guard usesCandidate(), let storage, storage.length == 1, hasMarkedText() == mark,
          !mark || markedRange() == NSRange(location: 0, length: 1),
          selectedRange() == NSRange(location: 1, length: 0) else { return false }
    return usesCandidate() && storage.string.utf16.elementsEqual("あ".utf16) && usesCandidate()
  }

  func begin(in window: NSWindow) {
    owner = window
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(gainedFocus), name: NSWindow.didBecomeKeyNotification,
                       object: window)
    center.addObserver(self, selector: #selector(gainedFocus), name: NSApplication.didBecomeActiveNotification,
                       object: NSApp)
    center.addObserver(self, selector: #selector(focusLost), name: NSWindow.didResignKeyNotification,
                       object: window)
    center.addObserver(self, selector: #selector(focusLost), name: NSApplication.willResignActiveNotification,
                       object: NSApp)
    center.addObserver(self, selector: #selector(sourceChanged),
                       name: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil)
  }

  @objc private func gainedFocus(_ notification: Notification) { checkFocus() }

  func checkFocus() {
    // Consume activation notifications only after AppKit sets the responder.
    DispatchQueue.main.async { [weak self] in self?.observeBlankField() }
  }

  private func observeBlankField() {
    guard phase == .starting, let owner, owner.isKeyWindow, NSApp.isActive else { return }
    context = inputContext
    storage = textStorage
    guard focused(), empty(), let source = context?.selectedKeyboardInputSource,
          source != candidate, !source.isEmpty, phase == .starting else { return stopObserving() }
    originalSource = source
    NotificationCenter.default.addObserver(self, selector: #selector(storageChanged),
                                            name: NSTextStorage.didProcessEditingNotification, object: storage)
    phase = .blank
    emit("focused_empty")
  }

  @objc private func sourceChanged(_ notification: Notification) {
    guard phase != .starting, phase != .ended else { return }
    guard focused(), let source = context?.selectedKeyboardInputSource else { return stopObserving() }
    switch phase {
    case .blank where source == candidate && empty() && phase == .blank:
      phase = .armed
      emit("candidate_empty")
    case .armed where source == originalSource && empty():
      finish("restored_empty")
    case .inserted where source == originalSource && storage?.length == 1 && !hasMarkedText()
         && selectedRange() == NSRange(location: 1, length: 0):
      // No body reads after the source switch. Any out-of-band mutation
      // (including replacing text with the same text) invalidates the run.
      finish("restored_after_insert")
    default:
      stopObserving()
    }
  }

  @objc private func storageChanged(_ notification: Notification) {
    guard let storage, storage.editedMask.contains(.editedCharacters) else { return }
    // A second character notification (including a reentrant edit) makes
    // the relationship between this callback and the observed state ambiguous.
    guard (phase == .marking && revision == 0) || (phase == .inserting && revision == 1) else {
      return stopObserving()
    }
    revision += 1
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if phase != .starting && newWindow !== owner { stopObserving() }
    super.viewWillMove(toWindow: newWindow)
  }

  override func resignFirstResponder() -> Bool {
    if phase != .starting { stopObserving() }
    return super.resignFirstResponder()
  }

  override func characterIndex(for point: NSPoint) -> Int {
    let observe = phase == .armed && usesCandidate()
    let result = super.characterIndex(for: point)
    if observe && usesCandidate() && phase == .armed { sawGeometry = true }
    return result
  }

  private func observe(_ expected: Phase, perform change: () -> Void) {
    let mark = expected == .armed
    guard phase == expected, usesCandidate(),
          mark ? empty() : reflected(mark: true), phase == expected else {
      return stopObserving()
    }
    let during: Phase = mark ? .marking : .inserting
    phase = during
    change()
    guard phase == during, usesCandidate(),
          reflected(mark: mark), phase == during, !mark || revision == 1 else { return stopObserving() }
    phase = mark ? .marked : .inserted
    emit(mark ? "mark_reflected" : "insertion_reflected")
  }

  override func setMarkedText(_ text: Any, selectedRange: NSRange, replacementRange: NSRange) {
    observe(.armed) {
      super.setMarkedText(text, selectedRange: selectedRange, replacementRange: replacementRange)
    }
  }

  override func insertText(_ text: Any, replacementRange: NSRange) {
    observe(.marked) { super.insertText(text, replacementRange: replacementRange) }
  }
}

@main
@MainActor
private struct NativeFieldHost {
  static func main() {
    guard #available(macOS 14.0, *), isGuestInvocation() else { exit(EX_UNAVAILABLE) }
    let app = NSApplication.shared
    guard app.setActivationPolicy(.regular) else { exit(EX_UNAVAILABLE) }
    let frame = NSRect(x: 0, y: 0, width: 440, height: 120)
    let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.isRestorable = false
    window.title = "Titiq — disposable input field"
    let field = OwnedField(frame: frame)
    field.isRichText = false
    field.allowsUndo = false
    field.isContinuousSpellCheckingEnabled = false
    field.isAutomaticSpellingCorrectionEnabled = false
    field.isAutomaticTextReplacementEnabled = false
    field.isAutomaticTextCompletionEnabled = false
    window.contentView = field
    field.begin(in: window)
    window.center()
    window.makeKeyAndOrderFront(nil)
    guard window.makeFirstResponder(field) else { exit(EX_UNAVAILABLE) }
    app.activate()
    field.checkFocus()
    // A deadline can only reject. There is no sleep-based success path.
    DispatchQueue.main.asyncAfter(deadline: .now() + 30) { field.stopObserving() }
    withExtendedLifetime(window) { app.run() }
    exit(EX_UNAVAILABLE)
  }
}
