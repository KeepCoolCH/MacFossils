import Foundation
import CoreServices

struct FossilInspection {
    var size: Int64 = 0
    var latestModification: Date?
    var lastOpened: Date?
    var creationDate: Date?
    var complete = true
    var hasUserData = false
    var hasSymbolicLinks = false
    var fileCount = 0
    var nestedIdentifiers: [String: URL] = [:]
    var directSubfolders: [URL] = []

    var latestActivity: Date? { [latestModification, lastOpened].compactMap { $0 }.max() }

    static func read(_ url: URL, limit: Int = 20_000, timeLimit: TimeInterval = 0.5) -> FossilInspection {
        var result = FossilInspection()
        let start = Date()
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .creationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
        func inspect(_ item: URL, directChild: Bool = false) {
            do {
                let values = try item.resourceValues(forKeys: keys)
                if values.isSymbolicLink == true {
                    result.hasSymbolicLinks = true
                    return
                }
                result.latestModification = [result.latestModification, values.contentModificationDate].compactMap { $0 }.max()
                if values.isDirectory != true {
                    result.size += Int64(values.fileSize ?? 0)
                    result.fileCount += 1
                }
                let name = item.lastPathComponent.lowercased()
                if values.isDirectory == true, directChild {
                    result.directSubfolders.append(item)
                }
                if item != url, values.isDirectory == true, FossilAnalyzer.isIdentifier(name),
                   result.nestedIdentifiers[name] == nil {
                    result.nestedIdentifiers[name] = item
                }
                if ["db", "sqlite", "sqlite3", "pdf", "docx", "pages", "photoslibrary", "keychain", "keychain-db"].contains(item.pathExtension.lowercased()) || ["documents", "profiles", "backups"].contains(name) {
                    result.hasUserData = true
                }
            } catch { result.complete = false }
        }
        inspect(url)
        result.creationDate = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        if let item = MDItemCreate(nil, url.path as CFString) {
            result.lastOpened = MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
        }
        let root = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard root?.isDirectory == true, root?.isSymbolicLink != true else { return result }
        var count = 0
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in result.complete = false; return true }) else {
            result.complete = false
            return result
        }
        for case let child as URL in enumerator {
            if Task.isCancelled || count >= limit || Date().timeIntervalSince(start) >= timeLimit {
                result.complete = false
                break
            }
            inspect(child, directChild: enumerator.level == 1)
            count += 1
        }
        return result
    }
}

struct FossilHistoryRecord: Codable {
    var owners: [InstalledAppScanner.InstalledApp]
    var identifiers: [String]
    var firstSeen: Date
    var lastSeen: Date
    var missingSince: Date?
    var missingScans: Int
    var latestModification: Date?
    var unchangedSince: Date
    var size: Int64
    var fileCount: Int
}

struct FossilHistory: Codable {
    var records: [String: FossilHistoryRecord] = [:]

    static var storageURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MacFossils/scan-history-v1.json")
    }

    static func load(from url: URL = storageURL) throws -> FossilHistory {
        guard FileManager.default.fileExists(atPath: url.path) else { return FossilHistory() }
        return try JSONDecoder().decode(FossilHistory.self, from: Data(contentsOf: url))
    }

    func save(to url: URL = storageURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}

struct LaunchInspection {
    var target: URL?
    var missing = false
    var present = false
    var evidence: [String] = []

    static func read(_ plist: [String: Any], exists: (String) -> Bool = FileManager.default.fileExists(atPath:)) -> LaunchInspection {
        let arguments = plist["ProgramArguments"] as? [String] ?? []
        guard let executable = (plist["Program"] as? String) ?? arguments.first, executable.hasPrefix("/") else {
            return LaunchInspection(evidence: ["Launch target is relative or unspecified; ownership remains unclear."])
        }
        var target = executable
        let executableName = URL(fileURLWithPath: executable).lastPathComponent
        let interpreters = ["sh", "bash", "zsh", "fish", "python", "python3", "perl", "ruby", "node", "osascript"]
        if interpreters.contains(executableName) || executableName.hasPrefix("python3.") {
            let scriptArguments = Array(arguments.dropFirst())
            guard let first = scriptArguments.first, !first.hasPrefix("-"), first.hasPrefix("/") else {
                return LaunchInspection(evidence: ["Interpreter command requires manual review; inline commands and relative scripts are not inferred."])
            }
            target = first
        } else if ["env", "open"].contains(executableName) {
            return LaunchInspection(evidence: ["Indirect launch command requires manual review."])
        }
        let url = URL(fileURLWithPath: target).standardizedFileURL
        let present = exists(target)
        var missing = false
        if !present {
            do {
                _ = try url.resourceValues(forKeys: [.isRegularFileKey])
            } catch {
                let failure = error as NSError
                let underlying = failure.userInfo[NSUnderlyingErrorKey] as? NSError
                missing = (failure.domain == NSCocoaErrorDomain
                    && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code))
                    || (failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT))
                    || (underlying?.domain == NSPOSIXErrorDomain && underlying?.code == Int(ENOENT))
            }
        }
        let detail = present ? "Launch target exists: \(target)" : missing ? "Launch target is missing: \(target)" : "Launch target could not be verified: \(target)"
        return LaunchInspection(target: url, missing: missing, present: present, evidence: [detail])
    }
}

struct AppDataRule {
    let path: String
    let owners: [String: String]

    static let defaults = [
        AppDataRule(path: "Library/Application Support/Firefox", owners: ["org.mozilla.firefox": "Firefox"]),
        AppDataRule(path: "Library/Application Support/Code", owners: ["com.microsoft.VSCode": "Visual Studio Code"]),
        AppDataRule(path: "Library/Application Support/Google/Chrome", owners: ["com.google.Chrome": "Google Chrome"]),
        AppDataRule(path: "Library/Caches/Adobe Camera Raw 2", owners: [
            "com.adobe.Photoshop": "Adobe Photoshop",
            "com.adobe.LightroomClassicCC7": "Adobe Lightroom Classic"
        ])
    ]

    static func contains(_ directory: String, _ path: String) -> Bool {
        directory == path || path.hasPrefix(directory + "/")
    }
}

enum PackagePathEvidence {
    static func packageIDs(for url: URL) -> [String] {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/pkgutil")
        process.arguments = ["--file-info-plist", url.path]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return [] }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let entries = plist["path-info"] as? [[String: Any]] else { return [] }
        return Set(entries.compactMap { $0["pkgid"] as? String }).sorted()
    }
}

struct LaunchReference {
    let service: String
    let configuration: String
    let path: String

    static func scan(roots: [URL]) -> [Self] {
        roots.flatMap { root -> [Self] in
            let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            return files.flatMap { url -> [Self] in
                guard !Task.isCancelled, url.pathExtension == "plist",
                      let data = try? Data(contentsOf: url),
                      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return [] }
                return read(plist, configuration: url.path)
            }
        }
    }

    static func read(_ plist: [String: Any], configuration: String) -> [Self] {
        let arguments = plist["ProgramArguments"] as? [String] ?? []
        let launch = LaunchInspection.read(plist)
        guard launch.present, let program = (plist["Program"] as? String) ?? arguments.first,
              FileManager.default.isExecutableFile(atPath: program) else { return [] }
        let service = plist["Label"] as? String ?? URL(fileURLWithPath: configuration).lastPathComponent
        let paths = [launch.target?.path, plist["WorkingDirectory"] as? String].compactMap { $0 }
        let operands = arguments.dropFirst().map { argument in
            guard argument.hasPrefix("--"), let equals = argument.firstIndex(of: "=") else { return argument }
            return String(argument[argument.index(after: equals)...])
        }
        return Set(paths + operands).sorted().compactMap { path in
            guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else { return nil }
            return Self(service: service, configuration: configuration, path: URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
        }
    }
}

struct AppFileMatch: Identifiable {
    let url: URL
    let category: FossilCategory
    let evidence: [String]
    let verified: Bool
    var hasPathEvidence = false

    var supportsKeep: Bool { verified || hasPathEvidence }

    var id: String { url.standardizedFileURL.path }

    var canSelectForTrash: Bool {
        verified && ![.groupContainers, .launchAgents, .launchDaemons].contains(category)
            && AppDataRule.contains(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library").path, id)
    }
}

struct AppFileIndex {
    struct Association {
        let app: InstalledAppScanner.InstalledApp
        let match: AppFileMatch
    }

    var byApp: [InstalledAppScanner.InstalledApp: [AppFileMatch]] = [:]
    var byScanEntry: [String: [Association]] = [:]
}

extension InstalledAppScanner.Inventory {
    func exactNameOwners(for name: String) -> [InstalledAppScanner.InstalledApp] {
        names[name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? []
    }

    func fileNameOwners(for name: String, category: FossilCategory) -> Set<InstalledAppScanner.InstalledApp> {
        var matches = Set(exactNameOwners(for: name))
        if category == .preferences {
            let settingsSuffix = #"(?i)\s+[0-9]+(?:\.[0-9]+)*\s+settings$"#
            let productName = name.lowercased().replacingOccurrences(of: settingsSuffix, with: "", options: .regularExpression)
            guard productName != name.lowercased(), productName.count >= 5 else { return matches }
            let versionSuffix = #"\s+[0-9]+(?:\.[0-9]+)*$"#
            for (alias, apps) in names where alias.replacingOccurrences(of: versionSuffix, with: "", options: .regularExpression) == productName {
                matches.formUnion(apps)
            }
            return matches
        }
        guard category == .logs, !FossilAnalyzer.isIdentifier(name) else { return matches }
        let ignored = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "_-"))
        func compact(_ value: String) -> String {
            value.lowercased().components(separatedBy: ignored).joined()
        }
        let key = compact(name)
        guard key.count >= 5 else { return matches }
        for (alias, apps) in names where compact(alias) == key {
            matches.formUnion(apps)
        }
        return matches
    }

    func appFileMatch(at url: URL, category: FossilCategory, for app: InstalledAppScanner.InstalledApp, identity name: String) -> AppFileMatch? {
        let id = name.lowercased()
        let path = url.standardizedFileURL.path
        var evidence: [String] = []
        var verified = false
        var hasPathEvidence = false
        if app.bundleID.caseInsensitiveCompare(name) == .orderedSame {
            evidence.append("Exact bundle ID: \(app.bundleID)")
            verified = true
        } else if owners[id]?.contains(app) == true {
            hasPathEvidence = true
            evidence.append("App component or group identifier: \(name)")
        }
        if appSupportPaths[path]?.contains(app) == true {
            hasPathEvidence = true
            evidence.append("Path referenced in the app’s configuration")
        }
        if fileNameOwners(for: name, category: category).contains(app), !verified {
            if exactNameOwners(for: name).contains(app) {
                evidence.append("Exact app name match")
            } else {
                evidence.append(category == .preferences ? "Versioned settings name matches app name" : "Log name matches app name ignoring separators")
            }
        }
        guard !evidence.isEmpty else { return nil }
        return AppFileMatch(url: url, category: category, evidence: evidence, verified: verified, hasPathEvidence: hasPathEvidence)
    }
}

struct FossilAssessment {
    var status: FossilStatus = .unknown
    var risk: FossilRisk = .review
    var attributionReason: String?
    var bundleID: String?
    var owners: [InstalledAppScanner.InstalledApp] = []
    var candidates: [String] = []
    var evidence: [String] = []
    var dataKind = "Potential user data"
    var history: FossilHistoryRecord?
}

struct FossilAnalyzer {
    var inventory: InstalledAppScanner.Inventory
    var rules = AppDataRule.defaults
    var home = FileManager.default.homeDirectoryForCurrentUser
    var scanRoot: URL?
    var packageIDs: (URL) -> [String] = { _ in [] }
    var signingIdentity: (URL) -> SigningIdentity? = { SigningIdentity.read($0, verify: true) }
    var lookup: (String) -> InstalledAppScanner.InstalledApp? = InstalledAppScanner.lookup

    func assess(url: URL, category: FossilCategory, inspection: FossilInspection, previous: FossilHistoryRecord?, thresholdDays: Int, now: Date = Date()) -> FossilAssessment {
        var result = FossilAssessment()
        let fm = FileManager.default
        var identifiers: Set<String> = []
        let identityName = Self.identityName(for: url, category: category)
        if Self.isIdentifier(identityName) { identifiers.insert(identityName) }
        var declaredIdentifier: String?
        var plist: [String: Any] = [:]
        if [.launchAgents, .launchDaemons].contains(category) {
            if let data = try? Data(contentsOf: url), let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                plist = values
                if let label = values["Label"] as? String, Self.isIdentifier(label) {
                    declaredIdentifier = label
                }
            } else {
                result.evidence.append("Launch configuration could not be read.")
            }
        }
        if category == .containers || category == .groupContainers {
            let metadata = url.appendingPathComponent(".com.apple.containermanagerd.metadata.plist")
            if let data = try? Data(contentsOf: metadata),
               let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               let id = values["MCMMetadataIdentifier"] as? String, Self.isIdentifier(id) {
                declaredIdentifier = id
                result.evidence.append("Container metadata identifies \(id).")
            }
        }
        if let declaredIdentifier {
            if Self.isIdentifier(identityName), identityName.caseInsensitiveCompare(declaredIdentifier) != .orderedSame {
                result.evidence.append("Filename suggests \(identityName); the configuration declares \(declaredIdentifier).")
            }
            identifiers = [declaredIdentifier]
        }
        let path = url.standardizedFileURL.path
        var ruleNames: [String: String] = [:]
        var sharedRule = false
        var nestedOwners: Set<InstalledAppScanner.InstalledApp> = []
        for rule in rules {
            let rulePath = home.appendingPathComponent(rule.path).standardizedFileURL.path
            let insideRule = AppDataRule.contains(rulePath, path)
            guard insideRule || (AppDataRule.contains(path, rulePath) && fm.fileExists(atPath: rulePath)) else { continue }
            for (id, name) in rule.owners.sorted(by: { $0.key < $1.key }) {
                result.evidence.append("Documented data path for \(name) (\(id)): \(rulePath)")
                if insideRule {
                    identifiers.insert(id)
                    ruleNames[id] = name
                } else {
                    let installed = (inventory.owners[id.lowercased()] ?? []).filter { fm.fileExists(atPath: $0.url.path) }
                    let verifiedOwners = installed + [lookup(id)].compactMap { $0 }
                    if !verifiedOwners.isEmpty {
                        nestedOwners.formUnion(verifiedOwners)
                        result.evidence.append("This folder contains a documented data location for installed app \(name).")
                    }
                }
            }
            sharedRule = sharedRule || (insideRule && rule.owners.count > 1)
        }
        if category == .applicationSupport, (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false {
            for (reference, apps) in inventory.appSupportPaths.sorted(by: { $0.key < $1.key })
                where AppDataRule.contains(reference, path) || (AppDataRule.contains(path, reference) && fm.fileExists(atPath: reference)) {
                for app in apps.sorted(by: { $0.url.path < $1.url.path }) where fm.fileExists(atPath: app.url.path) {
                    nestedOwners.insert(app)
                    result.evidence.append("App metadata for \(app.name) (\(app.bundleID)) references \(reference).")
                }
            }
        }
        var nameMatches: Set<InstalledAppScanner.InstalledApp> = []
        for association in inventory.appFileIndex?.byScanEntry[path] ?? [] {
            let match = association.match
            let app = association.app
            guard fm.fileExists(atPath: match.id), fm.fileExists(atPath: app.url.path),
                  (try? match.url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false else { continue }
            let reasons = match.evidence.joined(separator: "; ")
            result.evidence.append("App path match for \(app.name): \(match.id) (\(reasons)).")
            if match.supportsKeep {
                nestedOwners.insert(app)
            } else {
                nameMatches.insert(app)
                result.candidates.append("\(app.name) (indexed path match)")
            }
        }
        var relatedDirectories = inspection.nestedIdentifiers.values.sorted { $0.path < $1.path }
        if let scanRoot, AppDataRule.contains(scanRoot.standardizedFileURL.path, path) {
            var ancestor = url.deletingLastPathComponent().standardizedFileURL
            while ancestor.path != scanRoot.standardizedFileURL.path,
                  AppDataRule.contains(scanRoot.standardizedFileURL.path, ancestor.path) {
                relatedDirectories.append(ancestor)
                ancestor = ancestor.deletingLastPathComponent()
            }
        }
        for directory in relatedDirectories {
            let identifier = directory.lastPathComponent.lowercased()
            guard Self.isIdentifier(identifier),
                  (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false else { continue }
            for owner in inventory.owners[identifier] ?? []
                where owner.bundleID.caseInsensitiveCompare(identifier) == .orderedSame
                    && fm.fileExists(atPath: owner.url.path) {
                nestedOwners.insert(owner)
                result.evidence.append("Related folder \(directory.path) matches the bundle identifier of \(owner.name).")
            }
        }
        let packages = packageIDs(url)
        for id in packages {
            result.evidence.append("Package \(id) lists this exact path in its installation receipt (historical provenance).")
        }
        let canonical = url.resolvingSymlinksInPath().path
        let openFiles = inventory.openFilesByPath[canonical] ?? []
        for file in openFiles.prefix(12) {
            result.evidence.append("Open during scan: \(file.path) by \(file.command) (PID \(file.pid)).")
        }
        if openFiles.count > 12 {
            result.evidence.append("\(openFiles.count - 12) additional open file references.")
        }
        let references = inventory.launchReferences.filter { AppDataRule.contains(canonical, $0.path) }
        for reference in references {
            result.evidence.append("Launch service \(reference.service) references \(reference.path) (\(reference.configuration)).")
        }
        let primaryIdentifier = declaredIdentifier ?? (Self.isIdentifier(identityName) ? identityName : nil)
        var primaryOwners: Set<InstalledAppScanner.InstalledApp> = []
        var exact: Set<InstalledAppScanner.InstalledApp> = []
        for id in identifiers.sorted() {
            let indexedOwners = (inventory.owners[id.lowercased()] ?? []).filter { fm.fileExists(atPath: $0.url.path) }
            let registeredOwner = lookup(id)
            let resolved = Set(indexedOwners + [registeredOwner].compactMap { $0 })
            if primaryIdentifier?.caseInsensitiveCompare(id) == .orderedSame {
                primaryOwners.formUnion(resolved.filter {
                    $0.bundleID.caseInsensitiveCompare(id) == .orderedSame
                })
            }
            for owner in resolved.sorted(by: { $0.url.path < $1.url.path }) {
                exact.insert(owner)
                result.evidence.append("Identifier \(id) verified for \(owner.name): \(owner.url.path)")
            }
            if inventory.receipts.contains(id.lowercased()) {
                result.evidence.append("Installation receipt found for \(id); this is historical evidence only.")
            }
        }
        let launch = [.launchAgents, .launchDaemons].contains(category) ? LaunchInspection.read(plist) : LaunchInspection()
        result.evidence += launch.evidence
        var launchOwners: Set<InstalledAppScanner.InstalledApp> = []
        var signedLaunchOwners: Set<InstalledAppScanner.InstalledApp> = []
        var hasInstalledSigningTeam = false
        if let target = launch.target, launch.present {
            let path = target.resolvingSymlinksInPath().path
            for app in inventory.apps where path.hasPrefix(app.url.resolvingSymlinksInPath().path + "/") {
                exact.insert(app)
                launchOwners.insert(app)
                result.evidence.append("Launch target is inside \(app.name).")
            }
        }
        let isExecutable = (try? url.resourceValues(forKeys: [.isRegularFileKey, .isExecutableKey]))
        let executable = launch.present ? launch.target : (isExecutable?.isRegularFile == true && isExecutable?.isExecutable == true ? url : nil)
        var linkSources = identifiers.union(packages)
        if let executable, let signature = signingIdentity(executable) {
            linkSources.insert(signature.identifier)
            result.evidence.append("Verified code signature: \(signature.identifier) (team \(signature.team)).")
            for (owner, component) in inventory.signedComponents[signature] ?? [:]
                where fm.fileExists(atPath: owner.url.path) && signingIdentity(component) == signature {
                exact.insert(owner)
                if launch.present { signedLaunchOwners.insert(owner) }
                result.evidence.append("Signed component matches \(owner.name) (\(owner.bundleID)): \(component.path).")
            }
            for app in inventory.appsByTeam[signature.team] ?? []
                where !exact.contains(app) && fm.fileExists(atPath: app.url.path) {
                hasInstalledSigningTeam = true
                result.candidates.append("\(app.name) (same signing team only)")
            }
        }
        for source in linkSources.sorted() {
            for target in inventory.identifierLinks.successors(of: source).sorted() {
                identifiers.insert(target)
                let owners = (inventory.owners[target] ?? []).filter { fm.fileExists(atPath: $0.url.path) }
                let linkedOwners = Set(owners + [lookup(target)].compactMap { $0 })
                result.evidence.append("Confirmed local link: \(source) → \(target).")
                for owner in linkedOwners.sorted(by: { $0.url.path < $1.url.path }) {
                    exact.insert(owner)
                    result.evidence.append("Linked owner \(owner.name) (\(owner.bundleID)) verified on disk: \(owner.url.path).")
                }
                if linkedOwners.isEmpty { result.candidates.append("\(target) (local identifier link; installation unverified)") }
            }
        }
        let groupMembers: Set<InstalledAppScanner.InstalledApp> = category == .groupContainers
            ? (primaryIdentifier.flatMap { inventory.appGroupMembers[$0.lowercased()] } ?? [])
                .filter { fm.fileExists(atPath: $0.url.path) }
            : []
        if !groupMembers.isEmpty {
            exact = groupMembers
            result.attributionReason = "Verified app group membership"
            for member in groupMembers.sorted(by: { $0.name < $1.name }) {
                result.evidence.append("\(member.name) declares this App Group in its entitlements.")
            }
        } else if !primaryOwners.isEmpty {
            let otherIDs = Set(exact.union(nestedOwners).map { $0.bundleID.lowercased() })
            if otherIDs.subtracting(primaryOwners.map { $0.bundleID.lowercased() }).isEmpty == false {
                result.evidence.append("The exact app bundle identifier takes precedence over other associations.")
            }
            exact = primaryOwners
            if category == .containers {
                result.attributionReason = declaredIdentifier == nil ? "Exact container bundle ID" : "Bundle ID verified from container metadata"
            } else {
                result.attributionReason = "Exact bundle ID"
            }
        } else if !launchOwners.isEmpty || !signedLaunchOwners.isEmpty {
            exact = launchOwners.union(signedLaunchOwners)
            result.attributionReason = launchOwners.isEmpty ? "Verified helper signature" : "Program inside app bundle"
        } else if launch.missing {
            result.attributionReason = "Start program missing"
        }
        result.owners = exact.sorted { $0.url.path < $1.url.path }
        result.bundleID = !primaryOwners.isEmpty ? primaryIdentifier : declaredIdentifier ?? (identifiers.count == 1 ? identifiers.first : nil)
        if !exact.isEmpty {
            let shared = sharedRule || [.groupContainers, .applicationScripts].contains(category)
            if exact.count == 1 || shared || Set(exact.map { $0.bundleID.lowercased() }).count == 1 {
                result.status = .installed
                if shared { result.evidence.append("Shared data is protected while any verified owner is present.") }
                if result.attributionReason == nil {
                    if exact.contains(where: { owner in ruleNames.keys.contains { $0.caseInsensitiveCompare(owner.bundleID) == .orderedSame } }) {
                        result.attributionReason = sharedRule ? "Documented shared data path" : "Documented app data path"
                    } else if let id = primaryIdentifier,
                              (inventory.owners[id.lowercased()] ?? []).contains(where: { exact.contains($0) }) {
                        result.attributionReason = "Known app component or group ID"
                    }
                }
            } else {
                result.candidates += result.owners.map { "\($0.name) (conflicting evidence)" }
                result.owners = []
                result.attributionReason = nil
                result.evidence.append("Multiple conflicting owners were found; manual review is required.")
            }
        } else {
            result.evidence.append("No verified installed owner found. This alone does not prove orphaning.")
        }
        let associatedIDs = Set(exact.map { $0.bundleID.lowercased() })
        if primaryOwners.isEmpty && groupMembers.isEmpty && result.status == .installed && nestedOwners.contains(where: { !associatedIDs.contains($0.bundleID.lowercased()) }) {
            nestedOwners.formUnion(exact)
            result.status = .referenced
            result.evidence.append("Related folders point to more than one app; exclusive ownership is unclear.")
        }
        let relatedIdentifier = declaredIdentifier ?? identityName
        var relatedBundleOwners: [InstalledAppScanner.InstalledApp] = []
        if exact.isEmpty, Self.isIdentifier(relatedIdentifier) {
            var parts = relatedIdentifier.split(separator: ".")
            while parts.count > 3 {
                parts.removeLast()
                let parentID = parts.joined(separator: ".")
                let installed = (inventory.owners[parentID.lowercased()] ?? []).filter { app in
                    app.bundleID.caseInsensitiveCompare(parentID) == .orderedSame && fm.fileExists(atPath: app.url.path)
                }
                let owners = Set(installed + [lookup(parentID)].compactMap { $0 }).filter {
                    $0.bundleID.caseInsensitiveCompare(parentID) == .orderedSame
                }
                if !owners.isEmpty {
                    relatedBundleOwners = owners.sorted { $0.url.path < $1.url.path }
                    for app in relatedBundleOwners {
                        result.candidates.insert("\(app.name) (possible component)", at: 0)
                        result.evidence.append("Identifier \(relatedIdentifier) extends the installed bundle identifier \(app.bundleID) of \(app.name).")
                    }
                    break
                }
            }
        }
        let normalizedName = identityName.lowercased()
        let product = Self.isIdentifier(identityName) ? normalizedName.split(separator: ".").last.map(String.init) : nil
        let genericNames: Set<String> = ["app", "helper", "updater", "agent", "service", "support", "desktop", "launcher", "client", "editor", "browser"]
        let directNameMatches = inventory.exactNameOwners(for: normalizedName).filter { !exact.contains($0) }
        nameMatches.formUnion(directNameMatches)
        result.candidates += directNameMatches.map { "\($0.name) (exact name match)" }
        let versionedPreferenceMatches = category == .preferences
            ? inventory.fileNameOwners(for: normalizedName, category: category).subtracting(directNameMatches).subtracting(exact)
            : []
        nameMatches.formUnion(versionedPreferenceMatches)
        for app in versionedPreferenceMatches.sorted(by: { $0.name < $1.name }) {
            result.candidates.append("\(app.name) (versioned settings name)")
            result.evidence.append("The settings folder \(identityName) matches the product name of \(app.name).")
        }
        if category == .logs {
            let compactMatches = inventory.fileNameOwners(for: normalizedName, category: category)
                .subtracting(directNameMatches).subtracting(exact)
            nameMatches.formUnion(compactMatches)
            for app in compactMatches.sorted(by: { $0.name < $1.name }) {
                result.evidence.append("Log name \(identityName) matches the app name of \(app.name) ignoring separators.")
                result.candidates.append("\(app.name) (log name match)")
            }
        }
        if let product, product != normalizedName, !genericNames.contains(product) {
            let productMatches = inventory.exactNameOwners(for: product).filter { !exact.contains($0) }
            nameMatches.formUnion(productMatches)
            result.candidates += productMatches.map { "\($0.name) (name similarity only)" }
        }
        if category == .applicationSupport, result.status == .unknown {
            for folder in inspection.directSubfolders where !genericNames.contains(folder.lastPathComponent.lowercased()) {
                for app in inventory.exactNameOwners(for: folder.lastPathComponent) where fm.fileExists(atPath: app.url.path) {
                    nameMatches.insert(app)
                    result.candidates.append("\(app.name) (matching subfolder name)")
                    result.evidence.append("Subfolder \(folder.path) matches a name of \(app.name).")
                }
            }
        }
        var installedFolderVendorMatches: [InstalledAppScanner.InstalledApp] = []
        if category == .applicationSupport, result.status == .unknown, result.candidates.isEmpty,
           normalizedName.count >= 4, !genericNames.contains(normalizedName) {
            let vendorApps = inventory.apps.filter { app in
                let parts = app.bundleID.lowercased().split(separator: ".")
                return parts.count >= 3 && ["com", "org", "net", "io"].contains(String(parts[0]))
                    && parts[1] == normalizedName && fm.fileExists(atPath: app.url.path)
            }
            if !vendorApps.isEmpty {
                installedFolderVendorMatches = vendorApps
                let names = Set(vendorApps.map(\.name)).sorted()
                result.candidates.append("\(normalizedName.capitalized) (vendor match only)")
                result.evidence.append("Installed apps with a matching vendor identifier: \(names.joined(separator: ", ")).")
            }
        }
        for (id, name) in ruleNames where exact.allSatisfy({ $0.bundleID.lowercased() != id.lowercased() }) {
            result.candidates.append("\(name) (\(id), documented data path; installation unverified)")
        }
        var hasCorroboratedOrigin = false
        if exact.isEmpty, let vendor = Self.vendorNamespace(of: relatedIdentifier) {
            let arguments = plist["ProgramArguments"] as? [String]
            let command = (plist["Program"] as? String) ?? arguments?.first
            let supportRoot = "/Library/Application Support/"
            if let command, command.hasPrefix(supportRoot),
               let folder = command.dropFirst(supportRoot.count).split(separator: "/").first,
               folder.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).first?.lowercased() == vendor {
                hasCorroboratedOrigin = true
                result.candidates.insert("\(folder) (service path)", at: 0)
                result.evidence.append("The service identifier and configured program path both point to \(folder): \(command).")
            } else if result.candidates.isEmpty {
                result.candidates.append("\(vendor.capitalized) (identifier namespace)")
                result.evidence.append("Identifier \(relatedIdentifier) uses the \(vendor) namespace. This is a vendor hint.")
            }
        }
        var seenCandidates: Set<String> = []
        result.candidates = result.candidates.filter { seenCandidates.insert($0).inserted }
        let previousValid = previous.flatMap { prior -> FossilHistoryRecord? in
            if let created = inspection.creationDate, created > prior.lastSeen { return nil }
            if let declaredIdentifier, !prior.identifiers.contains(where: {
                $0.caseInsensitiveCompare(declaredIdentifier) == .orderedSame
            }) { return nil }
            return prior
        }
        var record = previousValid ?? FossilHistoryRecord(owners: [], identifiers: [], firstSeen: now, lastSeen: now, missingSince: nil, missingScans: 0, latestModification: inspection.latestModification, unchangedSince: now, size: inspection.size, fileCount: inspection.fileCount)
        let unchanged = record.latestModification == inspection.latestModification && record.size == inspection.size && record.fileCount == inspection.fileCount
        if !unchanged || !inspection.complete { record.unchangedSince = now }
        if result.status == .installed {
            record.owners = result.owners
            record.identifiers = primaryOwners.isEmpty ? identifiers.sorted() : [primaryIdentifier].compactMap { $0 }
            record.missingSince = nil
            record.missingScans = 0
        } else if !exact.isEmpty {
            record.missingSince = nil
            record.missingScans = 0
        } else if !record.owners.isEmpty {
            let previousOwnerPresent = record.owners.contains { owner in
                let id = owner.bundleID.lowercased()
                return lookup(id) != nil || (inventory.owners[id] ?? []).contains {
                    $0.bundleID.lowercased() == id && fm.fileExists(atPath: $0.url.path)
                } || Bundle(url: owner.url)?.bundleIdentifier?.lowercased() == id
            }
            let unavailableVolume = record.owners.contains { !Self.volumeAvailable(for: $0.url) }
            if previousOwnerPresent {
                result.evidence.append("A previously associated app is still installed; current evidence does not confirm ownership.")
                result.status = .referenced
                record.missingSince = nil
                record.missingScans = 0
            } else if unavailableVolume || !inventory.warnings.isEmpty || !inspection.complete {
                result.evidence.append("Owner absence cannot be confirmed because scan coverage is incomplete.")
                record.missingSince = nil
                record.missingScans = 0
            } else {
                if record.missingSince == nil { record.missingSince = now }
                record.missingScans += 1
                let missingSince = record.missingSince ?? now
                result.evidence.append("Previously verified owner absent in \(record.missingScans) scans since \(missingSince.formatted(date: .abbreviated, time: .omitted)).")
                if record.missingScans >= 2 && now.timeIntervalSince(missingSince) >= 7 * 86_400 && now.timeIntervalSince(record.unchangedSince) >= 7 * 86_400 && (inspection.latestActivity ?? now) <= missingSince {
                    result.status = .orphan
                    result.evidence.append("Owner absent and contents unchanged for at least seven days.")
                }
            }
        }
        if result.status == .unknown && exact.isEmpty && launch.missing && inspection.complete && Self.volumeAvailable(for: launch.target ?? url) {
            result.status = .orphan
            result.evidence.append("Missing launch target makes this a likely orphaned job, not a deletion guarantee.")
        }
        if !nestedOwners.isEmpty || !references.isEmpty || !openFiles.isEmpty {
            if result.status != .installed {
                result.status = .referenced
                result.owners = nestedOwners.sorted { $0.url.path < $1.url.path }
            }
            if result.attributionReason == nil {
                if !openFiles.isEmpty {
                    result.attributionReason = "File opened by a running process"
                } else if !references.isEmpty {
                    result.attributionReason = "Referenced by a background service"
                } else {
                    result.attributionReason = "Related app data path"
                }
            }
            record.missingSince = nil
            record.missingScans = 0
            result.evidence.append("Review before removing this item because an installed app, configured service or running process may depend on it.")
        }
        if exact.isEmpty, !relatedBundleOwners.isEmpty, result.status == .unknown || result.status == .orphan {
            result.status = .referenced
            result.owners = relatedBundleOwners
            result.attributionReason = "Related bundle ID"
            record.missingSince = nil
            record.missingScans = 0
        }
        if exact.isEmpty, hasCorroboratedOrigin, result.status == .unknown || result.status == .orphan {
            result.status = .referenced
            result.attributionReason = "Origin corroborated by service path"
            record.missingSince = nil
            record.missingScans = 0
        }
        if exact.isEmpty, result.status == .unknown, let vendor = Self.vendorNamespace(of: relatedIdentifier) {
            let parts = relatedIdentifier.lowercased().split(separator: ".")
            let product = String(parts[parts.first == "group" ? 3 : 2])
            if product.count >= 4, !genericNames.contains(product) {
                let productAliases = Set(inventory.names.flatMap { name, apps in
                    Self.matchesVendorProductName(name, vendor: vendor, product: product) ? apps : []
                })
                let matchingApps = inventory.apps.filter { app in
                    guard Self.vendorNamespace(of: app.bundleID) == vendor, fm.fileExists(atPath: app.url.path) else { return false }
                    let appParts = app.bundleID.lowercased().split(separator: ".")
                    let appProduct = String(appParts[appParts.first == "group" ? 3 : 2])
                    return appProduct == product || productAliases.contains(app) || Self.matchesVendorProductName(app.name, vendor: vendor, product: product)
                }
                if matchingApps.count == 1, let app = matchingApps.first {
                    result.status = .referenced
                    result.owners = [app]
                    result.attributionReason = "Matching vendor and product identifiers"
                    record.missingSince = nil
                    record.missingScans = 0
                    result.evidence.append("The vendor and product name or identifier in \(relatedIdentifier) match only \(app.name) (\(app.bundleID)) in the installed app inventory.")
                }
            }
        }
        if exact.isEmpty, hasInstalledSigningTeam, result.status == .unknown || result.status == .orphan {
            result.status = .referenced
            result.attributionReason = "Same signing team; exact app unconfirmed"
            record.missingSince = nil
            record.missingScans = 0
            result.evidence.append("An installed app shares the verified signing team. Keep this item until its exact app is known.")
        }
        if exact.isEmpty, result.status == .unknown || result.status == .orphan {
            let installedMatches = nameMatches.intersection(inventory.apps).filter { fm.fileExists(atPath: $0.url.path) }
            if !installedMatches.isEmpty {
                result.status = .referenced
                result.owners = installedMatches.sorted { $0.url.path < $1.url.path }
                result.attributionReason = installedMatches.isSubset(of: versionedPreferenceMatches)
                    ? "Versioned settings name matches installed app"
                    : "Name match with installed app"
                record.missingSince = nil
                record.missingScans = 0
                result.evidence.append("The name matches an installed app. Keep this item; the exact owner is unconfirmed.")
            }
        }
        if exact.isEmpty, result.status == .unknown || result.status == .orphan,
           let brew = inventory.homebrewExecutable, fm.isExecutableFile(atPath: brew.path) {
            let id = relatedIdentifier.lowercased()
            if ["homebrew", "org.homebrew", "com.homebrew"].contains(id)
                || id.hasPrefix("org.homebrew.") || id.hasPrefix("com.homebrew.") {
                result.status = .referenced
                result.attributionReason = "Homebrew is installed"
                result.candidates.insert("Homebrew (installed tool)", at: 0)
                result.evidence.append("Homebrew was found at \(brew.path), and the entry matches its name or identifier.")
                record.missingSince = nil
                record.missingScans = 0
            }
        }
        if exact.isEmpty, result.status == .unknown || result.status == .orphan {
            let namespace = Self.vendorNamespace(of: relatedIdentifier)
            let vendorMatches = namespace.map { vendor in
                inventory.apps.filter {
                    Self.vendorNamespace(of: $0.bundleID) == vendor && fm.fileExists(atPath: $0.url.path)
                }
            } ?? installedFolderVendorMatches
            if !vendorMatches.isEmpty {
                result.status = .referenced
                result.attributionReason = "Vendor match with installed apps"
                let vendorName = (namespace ?? normalizedName).capitalized
                let hint = "\(vendorName) (vendor match only)"
                if !result.candidates.contains(hint) { result.candidates.insert(hint, at: 0) }
                let names = Set(vendorMatches.map(\.name)).sorted()
                result.evidence.append("Installed apps with a matching vendor identifier: \(names.joined(separator: ", ")).")
                record.missingSince = nil
                record.missingScans = 0
            }
        }
        if result.owners.isEmpty, exact.isEmpty, let previousValid {
            let names = Set(previousValid.owners.map(\.name)).sorted()
            result.candidates.insert(contentsOf: names.map { "\($0) (previously associated)" }, at: 0)
            for name in names {
                result.evidence.append("Earlier scans associated this item with \(name).")
            }
        }
        if result.attributionReason == nil, result.owners.isEmpty, primaryIdentifier != nil {
            if category == .groupContainers {
                result.attributionReason = "Group ID found; no verified app-group member"
            } else if category == .containers {
                result.attributionReason = "Container ID found; no verified owner"
            }
        }
        if result.owners.isEmpty, result.candidates.isEmpty, let package = packages.sorted().first {
            result.candidates.append("\(package) (installation receipt)")
        }
        if inspection.hasSymbolicLinks {
            result.evidence.append("Symbolic links were not followed; linked data may belong to another owner.")
            if result.status == .orphan { result.status = .unknown }
        }
        if !inspection.complete {
            result.evidence.append("Content inspection was limited or encountered unreadable files; size is a lower bound.")
        }
        if !inventory.warnings.isEmpty { result.evidence.append("App inventory has coverage gaps; see scan notices.") }
        let disposable = [.caches, .logs, .savedState].contains(category) && !inspection.hasUserData
        result.dataKind = inspection.hasUserData ? "Contains databases, profiles or documents" : disposable ? "Cache, log or saved state data" : [.launchAgents, .launchDaemons].contains(category) ? "Background service configuration" : "Potential user data or settings"
        let old = inspection.latestActivity.map { now.timeIntervalSince($0) >= Double(max(1, thresholdDays)) * 86_400 } ?? false
        let ageForUnassignedItem = Double(max(365, thresholdDays)) * 86_400
        let hasUnavailableAppLocation = inventory.warnings.contains {
            $0.hasPrefix("App location unavailable:") || $0.hasPrefix("App location could not be read:")
        }
        let validThirdPartyIdentifier = primaryIdentifier.flatMap(Self.vendorNamespace) != nil
        let hasContainerIdentity = declaredIdentifier?.caseInsensitiveCompare(identityName) == .orderedSame
            && validThirdPartyIdentifier
        let containedInScanRoot = scanRoot.map {
            AppDataRule.contains($0.standardizedFileURL.path, path) && $0.standardizedFileURL.path != path
        } ?? false
        let identityEvidence: String?
        switch category {
        case .containers, .groupContainers:
            let rootName = category == .containers ? "Library/Containers" : "Library/Group Containers"
            let containerRoot = home.appendingPathComponent(rootName).standardizedFileURL.path
            identityEvidence = hasContainerIdentity && (containedInScanRoot || AppDataRule.contains(containerRoot, path))
                ? "The container metadata confirms its identifier." : nil
        case .launchAgents, .launchDaemons:
            identityEvidence = nil
        case .applicationSupport, .applicationScripts, .preferences, .caches, .savedState, .logs, .cronJobs, .other:
            if containedInScanRoot && !ruleNames.isEmpty {
                identityEvidence = "A documented data path identifies the former app."
            } else if containedInScanRoot && !packages.isEmpty {
                identityEvidence = "An installation receipt lists the exact path."
            } else if containedInScanRoot && validThirdPartyIdentifier,
                      [.applicationSupport, .applicationScripts, .preferences, .caches, .savedState, .logs].contains(category) {
                identityEvidence = "The name contains a full third-party app identifier."
            } else {
                identityEvidence = nil
            }
        }
        if result.status == .unknown, exact.isEmpty, inspection.complete,
           !hasUnavailableAppLocation, let identityEvidence,
           (!inspection.hasSymbolicLinks || category == .containers || category == .groupContainers),
           (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false,
           let activity = inspection.latestActivity, now.timeIntervalSince(activity) >= ageForUnassignedItem {
            result.status = .orphan
            result.attributionReason = "Old data with no installed owner"
            result.evidence.append(identityEvidence)
            result.evidence.append("No installed owner was found, and observed activity is older than the orphan threshold.")
        }
        result.risk = result.status == .orphan && disposable && old && inspection.complete && !inspection.hasSymbolicLinks ? .safe : result.status == .orphan && disposable ? .caution : .review
        if result.status == .installed { result.evidence.append("An owner is present; age alone does not make these files disposable.") }
        if inspection.latestActivity == nil { result.evidence.append("No reliable activity timestamp is available.") }
        result.evidence.append("Activity timestamps show observed changes or opens, not a complete read history.")
        record.lastSeen = now
        record.latestModification = inspection.latestModification
        record.size = inspection.size
        record.fileCount = inspection.fileCount
        result.history = record
        result.evidence = Array(NSOrderedSet(array: result.evidence)) as? [String] ?? result.evidence
        if path == FossilHistory.storageURL.deletingLastPathComponent().path {
            result.status = .installed
            result.risk = .review
            result.evidence.append("MacFossils stores its scan history here.")
        }
        return result
    }

    static func declaredIdentifier(at url: URL, category: FossilCategory) -> String? {
        let source: URL
        let key: String
        switch category {
        case .containers, .groupContainers:
            source = url.appendingPathComponent(".com.apple.containermanagerd.metadata.plist")
            key = "MCMMetadataIdentifier"
        case .launchAgents, .launchDaemons:
            source = url
            key = "Label"
        default:
            return nil
        }
        guard let data = try? Data(contentsOf: source),
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let id = values[key] as? String, isIdentifier(id) else { return nil }
        return id
    }

    static func matchesVendorProductName(_ name: String, vendor: String, product: String) -> Bool {
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }
        if words.joined() == product { return true }
        let vendorWords = vendor.split { !$0.isLetter && !$0.isNumber }
        return !vendorWords.isEmpty && words.starts(with: vendorWords)
            && words.dropFirst(vendorWords.count).joined() == product
    }

    static func vendorNamespace(of id: String) -> String? {
        guard isIdentifier(id) else { return nil }
        let parts = id.lowercased().split(separator: ".")
        let offset = parts.first == "group" ? 1 : 0
        guard parts.count >= offset + 3, ["com", "org", "net", "io"].contains(parts[offset]) else { return nil }
        let vendor = parts[offset + 1]
        guard vendor.count >= 3, !["example", "local", "unknown", "test"].contains(vendor) else { return nil }
        return String(vendor)
    }

    static func isIdentifier(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count >= 2 && parts.allSatisfy { part in
            !part.isEmpty && part.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }
        }
    }

    static func identityName(for url: URL, category: FossilCategory) -> String {
        let name = url.lastPathComponent
        let suffix = url.pathExtension.lowercased()
        switch category {
        case .preferences:
            guard suffix == "plist" else { return name }
            let stem = url.deletingPathExtension().lastPathComponent
            guard url.deletingLastPathComponent().lastPathComponent == "ByHost",
                  let separator = stem.lastIndex(of: "."),
                  UUID(uuidString: String(stem[stem.index(after: separator)...])) != nil else { return stem }
            return String(stem[..<separator])
        case .launchAgents, .launchDaemons:
            return suffix == "plist" ? url.deletingPathExtension().lastPathComponent : name
        case .savedState:
            return suffix == "savedstate" ? url.deletingPathExtension().lastPathComponent : name
        case .logs:
            let pattern = #"(?i)\.log(?:\.[0-9]+)?(?:\.(?:gz|bz2|xz|zst))?$"#
            return name.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        default:
            return name
        }
    }

    static func volumeAvailable(for url: URL) -> Bool {
        let parts = url.standardizedFileURL.pathComponents
        guard parts.count > 2, parts[1] == "Volumes" else { return true }
        return FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil)?.contains {
            $0.standardizedFileURL.path == "/Volumes/" + parts[2]
        } ?? false
    }
}
