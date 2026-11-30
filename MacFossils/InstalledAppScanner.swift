import Foundation
import AppKit
import Security

final class InstalledAppScanner {
    static let appleOwnedPrefixes: [String] = [
        "com.apple.",
        "com.Apple.",
        "com.iTunes",
        "com.iCloud"
    ]
    
    static let appleOwnedFolderNames: [String] = [
        "Apple",
        "com.apple",
        "AddressBook",
        "CallHistoryDB",
        "CallHistoryTransactions",
        "CloudDocs",
        "CoreData",
        "DataDetectors",
        "GeoServices",
        "HomeKit",
        "iCloud",
        "iTunes",
        "Maps",
        "MobileMeAccounts",
        "NetworkExtension",
        "Safari",
        "Siri",
        "Stocks",
        "Suggestions",
        "SyncServices",
        "Wallet",
        "WidgetKit",
        "NotificationCenter",
        "Passwords",
        "PassKit",
        "MediaAnalysis",
        "Knowledge",
        "NGL"
    ]
    
    struct InstalledApp: Codable, Hashable {
        let name: String
        let bundleID: String
        let url: URL
    }

    struct Inventory {
        var owners: [String: [InstalledApp]] = [:]
        var appGroupMembers: [String: Set<InstalledApp>] = [:]
        var names: [String: [InstalledApp]] = [:]
        var homebrewExecutable: URL?
        var appFileIndex: AppFileIndex?
        var appSupportPaths: [String: Set<InstalledApp>] = [:]
        var apps: [InstalledApp] = []
        var identifierLinks = LocalIdentifierLinks()
        var signedComponents: [SigningIdentity: [InstalledApp: URL]] = [:]
        var appsByTeam: [String: Set<InstalledApp>] = [:]
        var openFilesByPath: [String: [OpenFileUse]] = [:]

        mutating func indexOpenFiles(_ files: [OpenFileUse], roots: [URL]) {
            let paths = Set(roots.map { $0.resolvingSymlinksInPath().path })
            for file in files {
                let components = URL(fileURLWithPath: file.path).pathComponents
                var parent = ""
                for component in components.dropFirst() {
                    let child = parent + "/" + component
                    if paths.contains(parent) { openFilesByPath[child, default: []].append(file) }
                    parent = child
                }
            }
        }

        var launchReferences: [LaunchReference] = []
        var receipts: Set<String> = []
        var warnings: [String] = []

        mutating func add(_ app: InstalledApp, identifier: String) {
            let key = identifier.lowercased()
            if !(owners[key] ?? []).contains(app) {
                owners[key, default: []].append(app)
            }
            if !apps.contains(app) { apps.append(app) }
            addName(app.name, for: app)
        }

        mutating func addName(_ name: String, for app: InstalledApp) {
            let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty, !(names[key] ?? []).contains(app) else { return }
            names[key, default: []].append(app)
        }
    }

    private var visited: Set<String> = []
    private let checkpoint: @Sendable () -> Void
    private let onApp: @Sendable (InstalledApp) -> Void

    init(checkpoint: @escaping @Sendable () -> Void = {}, onApp: @escaping @Sendable (InstalledApp) -> Void = { _ in }) {
        self.checkpoint = checkpoint
        self.onApp = onApp
    }

    func scanInstalledApps(additionalPaths: [String] = []) -> Inventory {
        visited.removeAll()
        var inventory = Inventory()
        inventory.homebrewExecutable = Self.findHomebrew()
        let roots = ["/Applications", NSHomeDirectory() + "/Applications", "/System/Applications"]
        for path in Array(Set(roots + additionalPaths)).sorted() {
            if Task.isCancelled { return inventory }
            let url = URL(fileURLWithPath: path)
            if !FileManager.default.fileExists(atPath: path) {
                if additionalPaths.contains(path) {
                    inventory.warnings.append("App location unavailable: \(path)")
                }
                continue
            }
            scanDirectory(url, into: &inventory)
        }
        for app in NSWorkspace.shared.runningApplications {
            if Task.isCancelled { return inventory }
            if let url = app.bundleURL { scanBundle(url, parent: nil, into: &inventory) }
        }
        for path in [NSHomeDirectory() + "/Library/Receipts", "/Library/Receipts", "/var/db/receipts"] {
            if Task.isCancelled { return inventory }
            if Task.isCancelled { return inventory }
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: path) else { continue }
            do {
                for receipt in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                    inventory.receipts.insert(receipt.deletingPathExtension().lastPathComponent.lowercased())
                }
            } catch {
                inventory.warnings.append("Install history could not be read: \(path)")
            }
        }
        for path in ["/opt/homebrew/Cellar", "/usr/local/Cellar", "/opt/homebrew/Caskroom", "/usr/local/Caskroom", "/opt/local/bin", "/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin", "/Library/Frameworks", NSHomeDirectory() + "/Library/Frameworks", "/Library/Java/JavaVirtualMachines"] {
            if Task.isCancelled { return inventory }
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: path) else { continue }
            do {
                for item in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                    let name = item.deletingPathExtension().lastPathComponent
                    let app = InstalledApp(name: name, bundleID: "local-tool.\(name)", url: item)
                    inventory.names[name.lowercased(), default: []].append(app)
                }
            } catch {
                inventory.warnings.append("Tool location could not be read: \(path)")
            }
        }
        return inventory
    }

    private func scanDirectory(_ url: URL, into inventory: inout Inventory) {
        if url.pathExtension == "app" {
            scanBundle(url, parent: nil, into: &inventory)
            return
        }
        var failed = false
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in failed = true; return true }
        ) else {
            inventory.warnings.append("App location could not be read: \(url.path)")
            return
        }
        for case let item as URL in enumerator {
            if Task.isCancelled { return }
            if item.pathExtension == "app" { scanBundle(item, parent: nil, into: &inventory) }
        }
        if failed { inventory.warnings.append("Some apps could not be inspected in \(url.path)") }
    }

    private func scanBundle(_ url: URL, parent: InstalledApp?, into inventory: inout Inventory) {
        checkpoint()
        guard !Task.isCancelled else { return }
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL
        guard visited.insert(canonical.path).inserted else { return }
        guard let bundle = Bundle(url: canonical), let id = bundle.bundleIdentifier else {
            inventory.warnings.append("App identity could not be read: \(url.path)")
            return
        }
        let owner = parent ?? InstalledApp(name: url.deletingPathExtension().lastPathComponent, bundleID: id, url: canonical)
        inventory.add(owner, identifier: id)
        if parent == nil {
            onApp(owner)
            for key in ["CFBundleName", "CFBundleDisplayName"] {
                for metadata in [bundle.infoDictionary, bundle.localizedInfoDictionary] {
                    if let name = metadata?[key] as? String { inventory.addName(name, for: owner) }
                }
            }
        }
        if let metadata = bundle.infoDictionary {
            for path in Self.applicationSupportReferences(in: metadata) {
                inventory.appSupportPaths[path, default: []].insert(owner)
            }
        }
        if let signature = SigningIdentity.read(canonical) {
            inventory.signedComponents[signature, default: [:]][owner] = canonical
            if parent == nil { inventory.appsByTeam[signature.team, default: []].insert(owner) }
        }
        for group in Self.applicationGroups(at: canonical) {
            inventory.appGroupMembers[group.lowercased(), default: []].insert(owner)
            inventory.add(owner, identifier: group)
        }
        for subpath in ["Contents/Helpers", "Contents/Library", "Contents/PlugIns", "Contents/XPCServices", "Contents/Frameworks"] {
            let directory = canonical.appendingPathComponent(subpath)
            guard FileManager.default.fileExists(atPath: directory.path) else { continue }
            var failed = false
            if let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, _ in failed = true; return true }) {
                for case let child as URL in enumerator {
                    checkpoint()
                    if Task.isCancelled { return }
                    if ["app", "xpc", "appex"].contains(child.pathExtension) {
                        scanBundle(child, parent: owner, into: &inventory)
                    } else if let values = try? child.resourceValues(forKeys: [.isRegularFileKey, .isExecutableKey]),
                              values.isRegularFile == true, values.isExecutable == true,
                              let signature = SigningIdentity.read(child) {
                        inventory.signedComponents[signature, default: [:]][owner] = child
                    }
                }
            }
            if failed { inventory.warnings.append("Some components could not be inspected: \(directory.path)") }
        }
    }

    static func applicationSupportReferences(in value: Any, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Set<String> {
        let userRoot = home.appendingPathComponent("Library/Application Support").standardizedFileURL.path
        let systemRoot = "/Library/Application Support"
        var paths: Set<String> = []
        func visit(_ value: Any) {
            if let dictionary = value as? [String: Any] {
                dictionary.values.forEach(visit)
            } else if let array = value as? [Any] {
                array.forEach(visit)
            } else if let string = value as? String {
                let path = string.hasPrefix("~/") ? home.path + String(string.dropFirst()) : string
                guard path.hasPrefix(userRoot + "/") || path.hasPrefix(systemRoot + "/") else { return }
                let canonical = URL(fileURLWithPath: path).standardizedFileURL.path
                if canonical.hasPrefix(userRoot + "/") || canonical.hasPrefix(systemRoot + "/") {
                    paths.insert(canonical)
                }
            }
        }
        visit(value)
        return paths
    }

    static func applicationGroups(at url: URL) -> [String] {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return [] }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let values = information as? [String: Any],
              let entitlements = values[kSecCodeInfoEntitlementsDict as String] as? [String: Any] else { return [] }
        return entitlements["com.apple.security.application-groups"] as? [String] ?? []
    }

    static func findHomebrew() -> URL? {
        let fm = FileManager.default
        for path in ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"] {
            guard fm.isExecutableFile(atPath: path) else { continue }
            let executable = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            let support = executable.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Library/Homebrew/brew.sh")
            if fm.isReadableFile(atPath: support.path) { return executable }
        }
        return nil
    }

    static func lookup(_ identifier: String) -> InstalledApp? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier),
              FileManager.default.fileExists(atPath: url.path),
              let bundle = Bundle(url: url),
              bundle.bundleIdentifier?.lowercased() == identifier.lowercased() else { return nil }
        return InstalledApp(name: url.deletingPathExtension().lastPathComponent, bundleID: identifier, url: url)
    }

    static func isAppleOwned(bundleID: String) -> Bool {
        appleOwnedPrefixes.contains { bundleID.lowercased().hasPrefix($0.lowercased()) }
    }

    static func isAppleOwnedFolder(name: String) -> Bool {
        appleOwnedFolderNames.contains { $0.lowercased() == name.lowercased() } || isAppleOwned(bundleID: name)
    }
}

struct SigningIdentity: Hashable {
    let identifier: String
    let team: String

    static func read(_ url: URL, verify: Bool = false) -> Self? {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let values = info as? [String: Any],
              let identifier = values[kSecCodeInfoIdentifier as String] as? String,
              let team = values[kSecCodeInfoTeamIdentifier as String] as? String,
              !identifier.isEmpty, !team.isEmpty else { return nil }
        if verify && SecStaticCodeCheckValidity(code, [], nil) != errSecSuccess { return nil }
        return Self(identifier: identifier, team: team)
    }
}

struct LocalIdentifierLinks {
    let targets: [String: Set<String>]

    init(_ text: String = "") {
        var targets: [String: Set<String>] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: "=", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard pair.count == 2, pair[0] != pair[1], pair.allSatisfy({
                $0.contains(".") && $0.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0) }
            }) else { continue }
            targets[pair[0], default: []].insert(pair[1])
        }
        self.targets = targets
    }

    func successors(of identifier: String) -> Set<String> {
        let start = identifier.lowercased()
        var visited: Set<String> = [start]
        var pending = [start]
        while let key = pending.popLast() {
            for target in targets[key] ?? [] where visited.insert(target).inserted {
                pending.append(target)
            }
        }
        visited.remove(start)
        return visited
    }
}

struct OpenFileUse: Hashable {
    let pid: Int
    let command: String
    let path: String

    static func snapshot() -> [Self] {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-n", "-P", "-S", "2", "-F0pcfn", "-a", "-d", "0-65535"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return [] }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return parse(data)
    }

    static func parse(_ data: Data) -> [Self] {
        var pid: Int?
        var command = ""
        var descriptor = false
        var files: Set<Self> = []
        for field in data.split(separator: 0) {
            let bytes = field.drop(while: { $0 == 10 })
            guard let kind = bytes.first, let value = String(bytes: bytes.dropFirst(), encoding: .utf8) else { continue }
            switch kind {
            case 112:
                pid = Int(value)
                command = ""
                descriptor = false
            case 99:
                command = value
            case 102:
                descriptor = Int(value) != nil
            case 110:
                if descriptor, let pid, value.hasPrefix("/") {
                    files.insert(Self(pid: pid, command: command, path: URL(fileURLWithPath: value).resolvingSymlinksInPath().path))
                }
            default:
                break
            }
        }
        return files.sorted { ($0.path, $0.pid) < ($1.path, $1.pid) }
    }
}
