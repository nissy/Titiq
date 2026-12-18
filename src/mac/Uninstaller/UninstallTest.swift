// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import XCTest

@testable import TitiqUninstall

/// Acts in a temporary folder instead of as root; never outside it.
final class FakeSystem: NSObject, UninstallSystem {
    let root: URL
    var authorized = true
    /// The login item: true while registered; nil when it cannot be read.
    var loginItem: Bool? = true
    var loginItemStays = false
    /// rm on a path ending so does nothing, as if it failed silently.
    var keeps: String?
    /// The tool runs, but reading its end fails.
    var pipeFails: String?
    /// rm on a path ending so makes its folder unreadable instead.
    var hides: String?
    var events: [String] = []

    init(root: URL) { self.root = root }

    func authorize() -> Bool {
        events.append("authorize")
        return authorized
    }

    func loginItemRegistered() -> NSNumber? {
        loginItem.map { NSNumber(value: $0) }
    }

    func removeLoginItem() {
        events.append("login item")
        if !loginItemStays { loginItem = false }
    }

    var changed: Bool { events != ["authorize"] }

    func runAsRoot(_ tool: String, arguments: [String]) -> Bool {
        let path = arguments.last!
        precondition(path.hasPrefix(root.path + "/"), "outside the test folder: \(path)")
        events.append("\(tool) \(arguments.dropLast().joined(separator: " ")) "
                      + String(path.dropFirst(root.path.count + 1)))
        if let keeps, path.hasSuffix(keeps) { return true }
        if let hides, path.hasSuffix(hides) {
            chmod((path as NSString).deletingLastPathComponent, 0)
            return true
        }
        var info = stat()
        let isFolder = lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
        switch (tool, arguments.first) {
        // As the real tools: rm -f does not remove a folder, rmdir only an
        // empty one, and neither follows a link.
        case ("/bin/rm", "-rf"): try? FileManager.default.removeItem(atPath: path)
        case ("/bin/rm", "-f"): if !isFolder { unlink(path) }
        case ("/bin/rmdir", _): rmdir(path)
        default: return false
        }
        return pipeFails.map { !path.hasSuffix($0) } ?? true
    }
}

final class UninstallTest: XCTestCase {
    let product = "Titiq"
    let prefix = "jp.example.titiq"
    let strings = ["en": ["Mozc": "Titiq"], "ja": ["Mozc": "Titiq"]]
    var root: URL!
    var system: FakeSystem!
    var uninstall: Uninstall!
    /// Folders the test made unreadable, given back before the cleanup.
    var hidden: [String] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("uninstall_test_\(UUID().uuidString)")
        system = FakeSystem(root: root)
        uninstall = Uninstall(root: root, product: product, idPrefix: prefix, strings: strings)
        for item in uninstall.items { try install(item) }
    }

    override func tearDownWithError() throws {
        // Only real folders in the test folder: chmod follows links, and the
        // installed links name the input method's real bundle.
        for path in hidden + ["Library/LaunchAgents"] {
            chmod(url(path).path, 0o755)
        }
        try? FileManager.default.removeItem(at: root)
    }

    func url(_ path: String) -> URL { root.appendingPathComponent(path) }

    func hide(_ path: String) {
        hidden.append(path)
        chmod(url(path).path, 0)
    }

    func plist(_ value: [String: String]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
    }

    func install(_ item: Uninstall.Item) throws {
        let location = url(item.path)
        try FileManager.default.createDirectory(at: location.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        switch item.kind {
        case .bundle(let id):
            try bundle(location, id: id)
        case .agent(let label):
            try plist(["Label": label]).write(to: location)
        case .strings:
            // As the package installs it: text, not the uninstaller's copy.
            try Data("\"Mozc\" = \"Titiq\";\n".utf8).write(to: location)
        case .link(let destination):
            try FileManager.default.createSymbolicLink(atPath: location.path,
                                                       withDestinationPath: destination)
        }
    }

    func bundle(_ folder: URL, id: String) throws {
        let contents = folder.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try plist(["CFBundleIdentifier": id]).write(to: contents.appendingPathComponent("Info.plist"))
    }

    func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(url(path).path, &info) == 0
    }

    func userFile(_ path: String, _ text: String = "the user's") throws {
        try Data(text.utf8).write(to: url(path))
    }

    var all: [String] { uninstall.items.map(\.path) }
    var remaining: [String] { all.filter(exists) }

    /// Nothing changed: no login item, no file, no folder touched.
    func assertRefusedUnchanged(_ file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(uninstall.run(system), .refused, file: file, line: line)
        XCTAssertFalse(system.changed, "\(system.events)", file: file, line: line)
        XCTAssertEqual(system.loginItem, true, file: file, line: line)
    }

    func testRemovesEverythingTheWayItWasInstalled() {
        XCTAssertEqual(uninstall.run(system), .succeeded)
        XCTAssertEqual(remaining, [])
        XCTAssertFalse(exists("Applications/Titiq"))
        XCTAssertEqual(system.loginItem, false)
        // The rights come first, then the login item, then the files; the
        // uninstaller last of them.
        XCTAssertEqual(Array(system.events.prefix(2)), ["authorize", "login item"])
        XCTAssertEqual(system.events.filter { $0.hasPrefix("/bin/rm ") }.last,
                       "/bin/rm -rf Applications/Titiq/UninstallTitiq.app")
        // The folders that hold other things are not the package's.
        XCTAssertTrue(exists("Library/Input Methods"))
        XCTAssertTrue(exists("Library/LaunchAgents"))
    }

    func testKeepsTheUsersFileInTheApplicationsFolder() throws {
        try userFile("Applications/Titiq/notes.txt")
        XCTAssertEqual(uninstall.run(system), .succeeded)
        XCTAssertEqual(remaining, [])
        XCTAssertEqual(try String(contentsOf: url("Applications/Titiq/notes.txt"), encoding: .utf8),
                       "the user's")
        XCTAssertFalse(exists("Applications/Titiq/.localized"))
    }

    func testKeepsTheUsersFileInLocalized() throws {
        try userFile("Applications/Titiq/.localized/fr.strings")
        XCTAssertEqual(uninstall.run(system), .succeeded)
        XCTAssertEqual(remaining, [])
        XCTAssertTrue(exists("Applications/Titiq/.localized/fr.strings"))
    }

    func testNoRightsChangesNothing() {
        // AuthorizationCreate failing and the user cancelling both say no.
        system.authorized = false
        XCTAssertEqual(uninstall.run(system), .notAuthorized)
        XCTAssertFalse(system.changed)
        XCTAssertEqual(remaining, all)
    }

    // What is found wrong beforehand changes nothing.

    func testUnreadableLoginItemsDoNotStopTheRemoval() {
        // The login items API is deprecated; its silence must not keep Titiq.
        system.loginItem = nil
        XCTAssertEqual(uninstall.run(system), .succeeded)
        XCTAssertEqual(remaining, [])
    }

    func testAnUnreadableFolderChangesNothing() {
        hide("Library/LaunchAgents")
        assertRefusedUnchanged()
    }

    func testAnUnreadableBundleChangesNothing() {
        hide("Library/Input Methods/Titiq.app/Contents")
        assertRefusedUnchanged()
    }

    func testUsersTextInAStringsFileChangesNothing() throws {
        try userFile("Applications/Titiq/.localized/ja.strings", "\"Mozc\" = \"私のTitiq\";")
        assertRefusedUnchanged()
    }

    func testStringsThatCannotBeComparedChangeNothing() {
        uninstall = Uninstall(root: root, product: product, idPrefix: prefix, strings: ["en": strings["en"]!])
        assertRefusedUnchanged()
    }

    func testAFileWhereALinkWasInstalledChangesNothing() throws {
        let link = "Applications/Titiq/ConfigDialog.app"
        try FileManager.default.removeItem(at: url(link))
        try userFile(link)
        assertRefusedUnchanged()
    }

    func testAnotherLinkChangesNothing() throws {
        let link = "Applications/Titiq/DictionaryTool.app"
        try FileManager.default.removeItem(at: url(link))
        try FileManager.default.createSymbolicLink(atPath: url(link).path,
                                                   withDestinationPath: "/Applications/Other.app")
        assertRefusedUnchanged()
    }

    func testAnotherBundleChangesNothing() throws {
        let app = "Applications/Titiq/UninstallTitiq.app"
        try FileManager.default.removeItem(at: url(app))
        try bundle(url(app), id: "org.example.other")
        assertRefusedUnchanged()
    }

    func testAFolderWithoutInfoPlistChangesNothing() throws {
        try FileManager.default.removeItem(at: url("Library/Input Methods/Titiq.app/Contents/Info.plist"))
        assertRefusedUnchanged()
    }

    func testAnotherLaunchAgentChangesNothing() throws {
        let agent = "Library/LaunchAgents/\(prefix).Converter.plist"
        try plist(["Label": "org.example.other"]).write(to: url(agent))
        assertRefusedUnchanged()
    }

    func testALinkedParentChangesNothing() throws {
        let elsewhere = url("elsewhere")
        try FileManager.default.moveItem(at: url("Applications/Titiq"), to: elsewhere)
        try FileManager.default.createSymbolicLink(at: url("Applications/Titiq"),
                                                   withDestinationURL: elsewhere)
        assertRefusedUnchanged()
        XCTAssertTrue(exists("elsewhere/UninstallTitiq.app"))
    }

    func testALinkedLocalizedChangesNothing() throws {
        let elsewhere = url("elsewhere")
        try FileManager.default.moveItem(at: url("Applications/Titiq/.localized"), to: elsewhere)
        try FileManager.default.createSymbolicLink(at: url("Applications/Titiq/.localized"),
                                                   withDestinationURL: elsewhere)
        assertRefusedUnchanged()
        XCTAssertTrue(exists("elsewhere/en.strings"))
    }

    // A removal that started is judged on what it left.

    func testAFileLeftBehindFailsAndCanBeRunAgain() {
        system.keeps = ".Renderer.plist"
        XCTAssertEqual(uninstall.run(system), .failed)
        XCTAssertEqual(remaining, ["Library/LaunchAgents/\(prefix).Renderer.plist",
                                   "Applications/Titiq/UninstallTitiq.app"])
        system.keeps = nil
        XCTAssertEqual(uninstall.run(system), .succeeded)
        XCTAssertEqual(remaining, [])
    }

    func testAFailedReadOfTheToolKeepsTheUninstaller() {
        // The file went, but the tool's end was not seen: not a success, and
        // the uninstaller stays to be run again.
        system.pipeFails = ".Converter.plist"
        XCTAssertEqual(uninstall.run(system), .failed)
        XCTAssertEqual(remaining, ["Applications/Titiq/UninstallTitiq.app"])
        system.pipeFails = nil
        XCTAssertEqual(uninstall.run(system), .succeeded)
        XCTAssertEqual(remaining, [])
    }

    func testAFailedReadOfRmdirFails() {
        system.pipeFails = "/.localized"
        XCTAssertEqual(uninstall.run(system), .failed)
    }

    func testAFolderLeftEmptyFails() {
        system.keeps = "/.localized"
        XCTAssertEqual(uninstall.run(system), .failed)
        XCTAssertEqual(remaining, [])
    }

    func testALoginItemLeftChangesNoFile() {
        system.loginItemStays = true
        XCTAssertEqual(uninstall.run(system), .failed)
        XCTAssertEqual(remaining, all)
        XCTAssertFalse(system.events.contains { $0.hasPrefix("/bin/") })
    }

    func testNoLoginItemIsNotAFailure() {
        system.loginItem = false
        XCTAssertEqual(uninstall.run(system), .succeeded)
        XCTAssertFalse(system.events.contains("login item"))
    }

    func testAnItemThatCannotBeSeenAfterwardsFails() {
        system.hides = ".Converter.plist"
        XCTAssertEqual(uninstall.run(system), .failed)
    }

    func testADanglingInstalledLinkIsRemoved() {
        // The links name the input method's bundle by its real path, which
        // the test folder does not have: they point nowhere, and are not
        // followed.
        XCTAssertEqual(uninstall.run(system), .succeeded)
        XCTAssertFalse(exists("Applications/Titiq/ConfigDialog.app"))
    }

    func testWhatIsAlreadyGoneIsNotAFailure() throws {
        try FileManager.default.removeItem(at: url("Library/Input Methods/Titiq.app"))
        try FileManager.default.removeItem(at: url("Applications/Titiq/.localized"))
        XCTAssertEqual(uninstall.run(system), .succeeded)
        XCTAssertEqual(remaining, [])
    }
}
