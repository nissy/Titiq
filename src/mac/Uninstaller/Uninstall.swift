// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// What the uninstaller needs from the system. Uninstaller.mm gives the real
/// one; the test gives a fake that acts on a temporary folder.
@objc(TQUninstallSystem)
public protocol UninstallSystem {
    /// Asks the user for administrator rights. False when they cannot be had,
    /// including when the user cancels.
    func authorize() -> Bool
    /// Whether Titiq's login item is there; nil when the login items cannot
    /// be read. An item that cannot be resolved is not taken for Titiq's.
    func loginItemRegistered() -> NSNumber?
    /// Asks to remove Titiq's login item; loginItemRegistered tells whether
    /// it went.
    func removeLoginItem()
    /// Runs a tool as root and waits until it ends. False when it could not
    /// be run or waited for; what it did is checked on the files afterwards.
    func runAsRoot(_ tool: String, arguments: [String]) -> Bool
}

@objc(TQUninstallResult)
public enum UninstallResult: Int {
    case succeeded
    /// No rights were given, so nothing was changed.
    case notAuthorized
    /// Something is not as the package installed it, or cannot be read:
    /// nothing was changed.
    case refused
    /// The removal started and did not finish.
    case failed
}

/// Removes what Titiq's package installed, and nothing else (#311).
///
/// The package's items are listed here; tweak_installer_files.py puts them in
/// the package, check_package_names.py checks the package holds exactly
/// these in the applications folder, and preflight_titiq_release.sh refuses
/// a fresh installation while any of them remains. check_package_names_test.py
/// holds the lists to the same items.
///
/// Whatever can be found wrong beforehand changes nothing: an item that is
/// not what the package installed (another kind of file, another link, bundle,
/// label or text), a parent that is not a folder, or anything that cannot be
/// read. Only then does the removal start. The applications folder and its
/// .localized folder go only when nothing else is left in them.
@objc(TQUninstall)
public final class Uninstall: NSObject {

    enum Kind: Equatable {
        /// A bundle folder whose Info.plist names this identifier.
        case bundle(id: String)
        /// A launch agent with this Label.
        case agent(label: String)
        /// A strings file with these entries, as the package installs it.
        case strings(language: String)
        /// A symbolic link to exactly this destination.
        case link(destination: String)
    }

    struct Item: Equatable {
        let path: String
        let kind: Kind
    }

    let root: URL
    let product: String
    let idPrefix: String
    /// The entries of the .localized strings files, by language, as the
    /// uninstaller carries them from the same source as the package.
    let strings: [String: [String: String]]

    init(root: URL, product: String, idPrefix: String, strings: [String: [String: String]]) {
        self.root = root
        self.product = product
        self.idPrefix = idPrefix
        self.strings = strings
    }

    var applications: String { "Applications/\(product)" }
    var localized: String { "\(applications)/.localized" }

    /// The uninstaller is last: it goes only after the rest did.
    var items: [Item] {
        let resources = "/Library/Input Methods/\(product).app/Contents/Resources/"
        return [
            Item(path: "Library/Input Methods/\(product).app", kind: .bundle(id: idPrefix)),
            Item(path: "Library/LaunchAgents/\(idPrefix).Converter.plist",
                 kind: .agent(label: "\(idPrefix).Converter")),
            Item(path: "Library/LaunchAgents/\(idPrefix).Renderer.plist",
                 kind: .agent(label: "\(idPrefix).Renderer")),
            Item(path: "\(applications)/ConfigDialog.app",
                 kind: .link(destination: resources + "ConfigDialog.app/")),
            Item(path: "\(applications)/DictionaryTool.app",
                 kind: .link(destination: resources + "DictionaryTool.app/")),
            Item(path: "\(localized)/en.strings", kind: .strings(language: "en")),
            Item(path: "\(localized)/ja.strings", kind: .strings(language: "ja")),
            Item(path: "\(applications)/Uninstall\(product).app",
                 kind: .bundle(id: "\(idPrefix).Uninstall\(product)"))
        ]
    }

    /// The folders the items are in, from the top; none may be a link.
    var folders: [String] {
        ["Library", "Library/Input Methods", "Library/LaunchAgents", "Applications",
         applications, localized]
    }

    func url(_ path: String) -> URL { root.appendingPathComponent(path) }

    /// `kept`: not what the package installed, or it cannot be told (a file
    /// that cannot be read). Either way it must not be removed, and nothing
    /// is.
    enum Presence { case absent, installed, kept }

    func dictionary(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    /// lstat: a link is looked at, not followed.
    func presence(_ item: Item) -> Presence {
        let location = url(item.path)
        var info = stat()
        if lstat(location.path, &info) != 0 { return errno == ENOENT ? .absent : .kept }
        let type = info.st_mode & S_IFMT
        let installed: Bool
        switch item.kind {
        case .bundle(let id):
            installed = type == S_IFDIR &&
                dictionary(location.appendingPathComponent("Contents/Info.plist"))?["CFBundleIdentifier"]
                    as? String == id
        case .agent(let label):
            installed = type == S_IFREG && dictionary(location)?["Label"] as? String == label
        case .strings(let language):
            installed = type == S_IFREG && strings[language] != nil &&
                dictionary(location) as? [String: String] == strings[language]
        case .link(let destination):
            installed = type == S_IFLNK &&
                (try? FileManager.default.destinationOfSymbolicLink(atPath: location.path)) == destination
        }
        return installed ? .installed : .kept
    }

    /// True when every folder is a real folder or not there.
    func foldersAreFolders() -> Bool {
        folders.allSatisfy { path in
            var info = stat()
            if lstat(url(path).path, &info) != 0 { return errno == ENOENT }
            return info.st_mode & S_IFMT == S_IFDIR
        }
    }

    enum Emptiness { case absent, empty, kept, unknown }

    func emptiness(_ path: String) -> Emptiness {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: url(path).path).isEmpty
                ? .empty : .kept
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .absent
        } catch {
            return .unknown
        }
    }

    func run(_ system: UninstallSystem) -> UninstallResult {
        // Settings and files change only after the user gave the rights.
        guard system.authorize() else { return .notAuthorized }
        guard let installed = installedItems() else { return .refused }
        guard removeLoginItem(system) else { return .failed }
        // Every step is checked on what it left.
        let removed = removeFiles(installed, system)
        return isGone() && removed ? .succeeded : .failed
    }

    /// What there is to remove, or nil when anything is not as the package
    /// installed it or cannot be read: then nothing may change.
    private func installedItems() -> [Item]? {
        guard foldersAreFolders() else { return nil }
        let found = items.map { ($0, presence($0)) }
        guard !found.contains(where: { $0.1 == .kept }) else { return nil }
        return found.filter { $0.1 == .installed }.map { $0.0 }
    }

    /// The login item goes first. Only a removal seen to fail stops here,
    /// before any file. When the login items cannot be read (the API is
    /// deprecated and "no longer supported"), the files still go: the item
    /// would start the prelauncher in the app being removed, so nothing
    /// (#311, #297).
    private func removeLoginItem(_ system: UninstallSystem) -> Bool {
        guard system.loginItemRegistered()?.boolValue == true else { return true }
        system.removeLoginItem()
        return system.loginItemRegistered()?.boolValue != true
    }

    /// Whether every tool it started ran and was waited for. What they left,
    /// and what was not started, is for isGone to tell.
    private func removeFiles(_ installed: [Item], _ system: UninstallSystem) -> Bool {
        var succeeded = true
        func remove(_ item: Item) {
            let isBundle: Bool
            if case .bundle = item.kind { isBundle = true } else { isBundle = false }
            succeeded = system.runAsRoot("/bin/rm", arguments: [isBundle ? "-rf" : "-f", url(item.path).path])
                && succeeded
        }
        let uninstaller = items.last!
        installed.filter { $0 != uninstaller }.forEach(remove)
        // The uninstaller goes only after the rest did and every step so far
        // worked, so that a removal that did not finish can be run again.
        if succeeded, installed.contains(uninstaller),
           items.dropLast().allSatisfy({ presence($0) == .absent }) {
            remove(uninstaller)
        }
        for folder in [localized, applications] where emptiness(folder) == .empty {
            succeeded = system.runAsRoot("/bin/rmdir", arguments: [url(folder).path]) && succeeded
        }
        return succeeded
    }

    /// Judged on the files, not on what the tools reported: no item is left,
    /// and no folder that is empty or cannot be read.
    private func isGone() -> Bool {
        items.allSatisfy { presence($0) == .absent } && [localized, applications].allSatisfy { folder in
            switch emptiness(folder) {
            case .absent, .kept: true
            case .empty, .unknown: false
            }
        }
    }

    @objc public static func run(product: String, idPrefix: String,
                                 strings: [String: [String: String]],
                                 system: UninstallSystem) -> UninstallResult {
        Uninstall(root: URL(fileURLWithPath: "/"), product: product, idPrefix: idPrefix,
                  strings: strings).run(system)
    }
}
