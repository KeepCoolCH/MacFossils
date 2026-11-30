import Foundation
import AppKit
import Security

private final class AppPathSearchPriority: @unchecked Sendable {
    private let condition = NSCondition()
    private var activeSearches = 0

    func begin() {
        condition.lock()
        activeSearches += 1
        condition.unlock()
    }

    func end() {
        condition.lock()
        activeSearches -= 1
        if activeSearches == 0 { condition.broadcast() }
        condition.unlock()
    }

    func waitForSelectedApp() {
        condition.lock()
        defer { condition.unlock() }
        while activeSearches > 0 && !Task.isCancelled {
            _ = condition.wait(until: Date().addingTimeInterval(0.1))
        }
    }
}

@MainActor
class FossilScanner: ObservableObject {
    
    @Published var fossils: [FossilItem] = []
    @Published var isScanning: Bool = false
    @Published var scanProgress: Double = 0
    @Published var scanStatus: String = "Ready"
    @Published var isScanningApps: Bool = false
    @Published var isScanInProgress: Bool = false
    @Published var hasStartedScan: Bool = false
    @Published var selectedCategory: FossilCategory? = nil
    @Published var searchText: String = ""
    @Published var showOldUnassigned = false
    @Published var cleanupFilter: CleanupRecommendation?
    @Published var filterOrphansOnly: Bool = false
    @Published var filterStaleOnly: Bool = false
    @Published var hideInstalledApps: Bool = false
    @Published var staleThresholdDays: Int = 365
    @Published var totalScannedItems: Int = 0
    @Published var hasScanned: Bool = false
    
    @Published var localIdentifierLinks = UserDefaults.standard.string(forKey: "localIdentifierLinks") ?? "" {
        didSet { UserDefaults.standard.set(localIdentifierLinks, forKey: "localIdentifierLinks") }
    }

    @Published var scanWarnings: [String] = []
    @Published private(set) var restrictedStartupPath: String?
    @Published var additionalAppPaths: [String] = UserDefaults.standard.stringArray(forKey: "additionalAppPaths") ?? [] {
        didSet {
            UserDefaults.standard.set(additionalAppPaths, forKey: "additionalAppPaths")
            invalidateAppInventory()
        }
    }
    @Published private(set) var cancellationRequested = false
    @Published private(set) var hasPausedScan = false
    @Published private(set) var discoveredApps: [InstalledAppScanner.InstalledApp] = []
    private static let readingAppsStatus = "1 of 3: Reading installed apps before scanning…"

    var removableAppCount: Int { discoveredApps.filter(Self.canTrashApp).count }

    var displayedScanStatus: String {
        guard scanStatus == Self.readingAppsStatus else { return scanStatus }
        return scanStatus + " " + removableAppCount.formatted() + " found"
    }

    private var appFilesInventory: InstalledAppScanner.Inventory?
    private var appDiscoveryTask: Task<InstalledAppScanner.Inventory, Never>?
    private let appPathSearchPriority = AppPathSearchPriority()
    private var discoveryID = UUID()
    private var isIndexingAppPaths = false
    private var pausedSession: ScanSession?
    private var isUninstallingApp = false
    private var inventoryTask: Task<InstalledAppScanner.Inventory, Never>?
    private var locationTask: Task<ScanReport, Never>?
    
    // MARK: - Filtered fossils
    
    var oldUnassignedCount: Int { fossils.filter(isOldUnassigned).count }

    private func isOldUnassigned(_ item: FossilItem) -> Bool {
        guard item.status == .unknown || item.status == .orphan,
              let days = item.daysSinceLastUse else { return false }
        return days >= max(1, staleThresholdDays)
    }

    var filteredFossils: [FossilItem] {
        var result = fossils
        
        if let cat = selectedCategory {
            result = result.filter { $0.category == cat }
        }
        
        if showOldUnassigned { result = result.filter(isOldUnassigned) }
        if let cleanupFilter {
            result = result.filter { $0.recommendation == cleanupFilter }
        }
        if filterOrphansOnly {
            result = result.filter { $0.status == .orphan }
        }
        
        if hideInstalledApps {
            result = result.filter { $0.status != .installed }
        }
        
        if filterStaleOnly {
            result = result.filter {
                guard let days = $0.daysSinceLastUse else { return false }
                return days >= staleThresholdDays
            }
        }
        
        if !searchText.isEmpty {
            let q = searchText.lowercased()
            result = result.filter {
                $0.name.lowercased().contains(q) ||
                ($0.bundleIdentifier?.lowercased().contains(q) ?? false) ||
                ($0.matchedAppName?.lowercased().contains(q) ?? false)
            }
        }
        
        return result
    }
    
    var categoryCounts: [FossilCategory: Int] {
        var counts: [FossilCategory: Int] = [:]
        for fossil in fossils {
            counts[fossil.category, default: 0] += 1
        }
        return counts
    }
    
    var totalSize: Int64 {
        filteredFossils.reduce(0) { $0 + $1.fileSize }
    }
    
    var orphanCount: Int {
        fossils.filter { $0.status == .orphan }.count
    }
    
    // MARK: - Scan
    
    struct ScanSession {
        var locations: [ScanLocation]
        var thresholdDays: Int
        var history: FossilHistory
        var inventory: InstalledAppScanner.Inventory?
        var identifierLinks = LocalIdentifierLinks()
        var locationIndex = 0
        var completedPaths: Set<String> = []
        var warnings: [String] = []
    }

    func startScan() async {
        guard !isScanning, !isUninstallingApp else { return }
        var history = FossilHistory()
        var warnings: [String] = []
        do {
            history = try FossilHistory.load()
        } catch {
            warnings.append("Scan history could not be loaded; this scan starts without previous evidence.")
        }
        if hasScanned { invalidateAppInventory() }
        fossils = []
        totalScannedItems = 0
        scanProgress = 0
        hasScanned = false
        await runScan(ScanSession(locations: buildScanLocations(), thresholdDays: staleThresholdDays, history: history, identifierLinks: LocalIdentifierLinks(localIdentifierLinks), warnings: warnings))
    }

    func loadAppFilesInventory() async -> InstalledAppScanner.Inventory {
        while !Task.isCancelled {
            _ = await loadAppInventoryAttempt()
            if let appFilesInventory, appFilesInventory.appFileIndex != nil {
                return appFilesInventory
            }
        }
        return .init()
    }

    private func loadAppInventoryAttempt() async -> InstalledAppScanner.Inventory {
        if let appFilesInventory { return appFilesInventory }
        if let appDiscoveryTask { return await appDiscoveryTask.value }
        let paths = additionalAppPaths
        let locations = buildScanLocations()
        let id = UUID()
        discoveryID = id
        discoveredApps = []
        let priority = appPathSearchPriority
        let work = Task.detached(priority: .utility) { [weak self] in
            let scanner = InstalledAppScanner(checkpoint: { priority.waitForSelectedApp() }) { [weak self] app in
                Task { @MainActor [weak self] in
                    guard let self, self.discoveryID == id, self.appFilesInventory == nil,
                          !self.discoveredApps.contains(app) else { return }
                    self.discoveredApps.append(app)
                }
            }
            var inventory = scanner.scanInstalledApps(additionalPaths: paths)
            if !Task.isCancelled {
                await self?.showIndexingStatus(id: id)
                inventory.appFileIndex = Self.buildAppFileIndex(inventory: inventory, locations: locations, checkpoint: { priority.waitForSelectedApp() })
            }
            if !Task.isCancelled { await self?.finishAppDiscovery(inventory, id: id) }
            return inventory
        }
        appDiscoveryTask = work
        return await work.value
    }

    private func showIndexingStatus(id: UUID) {
        guard discoveryID == id else { return }
        isIndexingAppPaths = true
        if isScanningApps && !cancellationRequested {
            scanStatus = "1 of 3: Matching installed apps to data paths before scanning…"
        }
    }

    private func finishAppDiscovery(_ inventory: InstalledAppScanner.Inventory, id: UUID) {
        guard discoveryID == id else { return }
        isIndexingAppPaths = false
        appFilesInventory = inventory
        discoveredApps = inventory.apps
        appDiscoveryTask = nil
    }

    private func invalidateAppInventory() {
        discoveryID = UUID()
        isIndexingAppPaths = false
        appDiscoveryTask?.cancel()
        appDiscoveryTask = nil
        appFilesInventory = nil
    }

    func beginSelectedAppPathSearch() {
        appPathSearchPriority.begin()
    }

    func endSelectedAppPathSearch() {
        appPathSearchPriority.end()
    }

    func appFiles(for app: InstalledAppScanner.InstalledApp, inventory: InstalledAppScanner.Inventory?, quick: Bool = false) async -> [AppFileMatch] {
        if let index = inventory?.appFileIndex { return index.byApp[app] ?? [] }
        let locations = buildScanLocations()
        let work = Task.detached(priority: .userInitiated) {
            var available = inventory ?? InstalledAppScanner.Inventory()
            if inventory == nil {
                available.add(app, identifier: app.bundleID)
                if let bundle = Bundle(url: app.url) {
                    for metadata in [bundle.infoDictionary, bundle.localizedInfoDictionary] {
                        for key in ["CFBundleName", "CFBundleDisplayName"] {
                            if let name = metadata?[key] as? String { available.addName(name, for: app) }
                        }
                    }
                    if let metadata = bundle.infoDictionary {
                        for path in InstalledAppScanner.applicationSupportReferences(in: metadata) {
                            available.appSupportPaths[path, default: []].insert(app)
                        }
                    }
                }
            }
            return Self.buildAppFileIndex(inventory: available, locations: locations, only: app, directPathsOnly: quick).byApp[app] ?? []
        }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }

    nonisolated static func findAppFiles(for app: InstalledAppScanner.InstalledApp, inventory: InstalledAppScanner.Inventory, locations: [ScanLocation]) -> [AppFileMatch] {
        buildAppFileIndex(inventory: inventory, locations: locations, only: app).byApp[app] ?? []
    }

    nonisolated static func buildAppFileIndex(
        inventory: InstalledAppScanner.Inventory, locations: [ScanLocation],
        only selectedApp: InstalledAppScanner.InstalledApp? = nil, directPathsOnly: Bool = false,
        checkpoint: () -> Void = {}
    ) -> AppFileIndex {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey]
        let roots = Set(locations.map { $0.path.url.standardizedFileURL.path })
        var documented: [String: [AppDataRule]] = [:]
        for rule in AppDataRule.defaults {
            let path = fm.homeDirectoryForCurrentUser.appendingPathComponent(rule.path).standardizedFileURL.path
            documented[path, default: []].append(rule)
        }
        var index = AppFileIndex()
        var visited: Set<String> = []

        func inspect(_ url: URL, category: FossilCategory) {
            checkpoint()
            guard !Task.isCancelled else { return }
            let path = url.standardizedFileURL.path
            guard visited.insert(path).inserted,
                  (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false else { return }
            let identity = FossilAnalyzer.declaredIdentifier(at: url, category: category)
                ?? FossilAnalyzer.identityName(for: url, category: category)
            let rules = documented[path] ?? []
            var apps = inventory.fileNameOwners(for: identity, category: category)
            apps.formUnion(inventory.owners[identity.lowercased()] ?? [])
            apps.formUnion(inventory.appSupportPaths[path] ?? [])
            for rule in rules {
                for id in rule.owners.keys {
                    apps.formUnion((inventory.owners[id.lowercased()] ?? []).filter {
                        $0.bundleID.caseInsensitiveCompare(id) == .orderedSame
                    })
                }
            }

            var entry = url.standardizedFileURL
            while entry.path != "/" && !roots.contains(entry.deletingLastPathComponent().path) {
                entry = entry.deletingLastPathComponent()
            }
            for app in apps where selectedApp == nil || selectedApp == app {
                var match = inventory.appFileMatch(at: url, category: category, for: app, identity: identity)
                if let rule = rules.first(where: { $0.owners.keys.contains {
                    $0.caseInsensitiveCompare(app.bundleID) == .orderedSame
                } }) {
                    match = AppFileMatch(url: url, category: category,
                        evidence: (match?.evidence ?? []) + ["Documented app data path"],
                        verified: (match?.verified ?? false) || rule.owners.count == 1, hasPathEvidence: true)
                }
                if let match {
                    index.byApp[app, default: []].append(match)
                    if entry.path != "/" {
                        index.byScanEntry[entry.path, default: []].append(.init(app: app, match: match))
                    }
                }
            }
        }

        for location in locations {
            if Task.isCancelled { break }
            if directPathsOnly, let selectedApp {
                let identifiers = inventory.owners.compactMap { id, owners in owners.contains(selectedApp) ? id : nil }
                let aliases = inventory.names.compactMap { name, owners in owners.contains(selectedApp) ? name : nil }
                let names = Set(identifiers + aliases + [selectedApp.bundleID, selectedApp.name])
                let suffixes: [String]
                switch location.category {
                case .preferences, .launchAgents, .launchDaemons: suffixes = ["", ".plist"]
                case .savedState: suffixes = ["", ".savedState"]
                case .logs: suffixes = ["", ".log"]
                default: suffixes = [""]
                }
                for name in names where !name.isEmpty && name != "." && name != ".." && !name.contains("/") {
                    for suffix in suffixes {
                        let url = location.path.url.appendingPathComponent(name + suffix)
                        if fm.fileExists(atPath: url.path) {
                            let canonical = (try? url.resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath
                            inspect(canonical.map { URL(fileURLWithPath: $0) } ?? url, category: location.category)
                        }
                    }
                }
                continue
            }
            guard let entries = try? fm.contentsOfDirectory(at: location.path.url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { continue }
            for entry in entries {
                if Task.isCancelled { break }
                inspect(entry, category: location.category)
                guard location.category == .applicationSupport,
                      let values = try? entry.resourceValues(forKeys: keys),
                      values.isDirectory == true, values.isSymbolicLink == false,
                      let children = try? fm.contentsOfDirectory(at: entry, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles]) else { continue }
                for child in children {
                    if Task.isCancelled { break }
                    inspect(child, category: location.category)
                }
            }
        }
        for path in Set(inventory.appSupportPaths.keys).union(documented.keys)
            where !Task.isCancelled && fm.fileExists(atPath: path) {
            let category = locations.first {
                AppDataRule.contains($0.path.url.standardizedFileURL.path, path)
            }?.category ?? .applicationSupport
            inspect(URL(fileURLWithPath: path), category: category)
        }
        for (app, matches) in index.byApp {
            index.byApp[app] = matches.sorted {
                if $0.verified != $1.verified { return $0.verified }
                return $0.id.localizedStandardCompare($1.id) == .orderedAscending
            }
        }
        return index
    }

    struct AppTrashResult {
        var appTrashed = false
        var trashedPaths: Set<String> = []
        var failures: [String] = []
    }

    nonisolated static func canTrashApp(_ app: InstalledAppScanner.InstalledApp) -> Bool {
        let url = app.url.standardizedFileURL
        let path = url.path
        let parentComponents = url.deletingLastPathComponent().pathComponents
        let isSampleScript = parentComponents.contains {
            $0.caseInsensitiveCompare("Sample Scripts.localized") == .orderedSame
                || $0.caseInsensitiveCompare("Sample Scripts") == .orderedSame
        }
        return url.pathExtension.lowercased() == "app"
            && !isSampleScript
            && !AppDataRule.contains("/System", path)
            && !AppDataRule.contains("/Volumes", path)
            && path != Bundle.main.bundleURL.standardizedFileURL.path
            && !parentComponents.contains { URL(fileURLWithPath: $0).pathExtension.lowercased() == "app" }
    }

    func uninstallApp(_ app: InstalledAppScanner.InstalledApp, selectedPaths: Set<String>, inventory: InstalledAppScanner.Inventory?) async -> AppTrashResult {
        guard !isUninstallingApp else { return AppTrashResult(failures: ["An uninstall is already in progress."]) }
        guard selectedPaths.isEmpty || inventory?.appFileIndex != nil else {
            return AppTrashResult(failures: ["Wait for app discovery to finish before removing associated data."])
        }
        let locations = buildScanLocations()
        let inventory = inventory ?? .init()
        let running = NSWorkspace.shared.runningApplications.contains { running in
            running.bundleURL?.resolvingSymlinksInPath().path == app.url.resolvingSymlinksInPath().path
        }
        guard !running else { return AppTrashResult(failures: ["Quit \(app.name) before moving it to Trash."]) }
        isUninstallingApp = true
        defer { isUninstallingApp = false }
        if isScanning {
            cancelScan()
            while isScanning {
                do {
                    try await Task.sleep(for: .milliseconds(50))
                } catch {
                    return AppTrashResult(failures: ["Uninstall was cancelled."])
                }
            }
        }
        let sharedID = inventory.apps.contains { other in
            other.url.resolvingSymlinksInPath().path != app.url.resolvingSymlinksInPath().path
                && other.bundleID.caseInsensitiveCompare(app.bundleID) == .orderedSame
                && FileManager.default.fileExists(atPath: other.url.path)
        }
        let work = Task.detached(priority: .utility) {
            var result = AppTrashResult()
            let fm = FileManager.default
            guard Self.canTrashApp(app),
                  Bundle(url: app.url)?.bundleIdentifier?.caseInsensitiveCompare(app.bundleID) == .orderedSame else {
                result.failures.append("The selected application could not be verified for removal.")
                return result
            }
            if !selectedPaths.isEmpty && sharedID {
                result.failures.append("Another installed copy uses this bundle ID. Shared data must stay in place.")
                return result
            }
            let verified = selectedPaths.isEmpty ? [] : Self.findAppFiles(for: app, inventory: inventory, locations: locations)
                .filter { $0.canSelectForTrash && selectedPaths.contains($0.id) }
            guard Set(verified.map(\.id)) == selectedPaths else {
                result.failures.append("One or more selected paths changed. Review the app files again.")
                return result
            }
            let homeLibrary = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library").resolvingSymlinksInPath().path
            guard verified.allSatisfy({ match in
                let canonical = match.url.resolvingSymlinksInPath().path
                let libraryPath = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library").standardizedFileURL.path
                return canonical == homeLibrary + String(match.id.dropFirst(libraryPath.count))
                    && AppDataRule.contains(homeLibrary, canonical) && canonical != homeLibrary
            }) else {
                result.failures.append("A selected path points outside the user Library.")
                return result
            }
            do {
                try Self.trashWithSystemAuthorization(app.url)
                result.appTrashed = true
            } catch {
                result.failures.append("\(app.url.path): \(error.localizedDescription)")
                return result
            }
            let paths = verified.sorted { $0.id.count < $1.id.count }
            for match in paths {
                if result.trashedPaths.contains(where: { AppDataRule.contains($0, match.id) }) { continue }
                do {
                    try Self.trashWithSystemAuthorization(match.url)
                    result.trashedPaths.insert(match.id)
                } catch {
                    result.failures.append("\(match.id): \(error.localizedDescription)")
                    if (error as NSError).domain == NSCocoaErrorDomain && (error as NSError).code == NSUserCancelledError { break }
                }
            }
            return result
        }
        let result = await work.value
        if result.appTrashed {
            pausedSession?.inventory = nil
            invalidateAppInventory()
            discoveredApps.removeAll { $0 == app }
            fossils.removeAll { item in result.trashedPaths.contains { AppDataRule.contains($0, item.url.standardizedFileURL.path) } }
        }
        return result
    }

    func resumeScan(saveHistory: Bool = true) async {
        guard !isScanning, !isUninstallingApp, let session = pausedSession else { return }
        await runScan(session, saveHistory: saveHistory)
    }

    func runScan(_ initialSession: ScanSession, saveHistory: Bool = true) async {
        guard !isScanning, !isUninstallingApp else { return }
        var session = initialSession
        isScanning = true
        cancellationRequested = false
        hasPausedScan = false
        pausedSession = nil
        isScanInProgress = true
        hasStartedScan = true
        scanWarnings = session.warnings
        defer {
            isScanning = false
            isScanningApps = false
            isScanInProgress = false
            hasStartedScan = false
            inventoryTask = nil
            locationTask = nil
        }
        if session.inventory?.appFileIndex == nil {
            scanStatus = isIndexingAppPaths
                ? "1 of 3: Matching installed apps to data paths before scanning…"
                : Self.readingAppsStatus
            isScanningApps = true
            let launchRoots = session.locations.filter { [.launchAgents, .launchDaemons].contains($0.category) }.map { $0.path.url }
            let roots = session.locations.map { $0.path.url }
            let links = session.identifierLinks
            let sessionWarnings = session.warnings
            let inventoryWork = Task.detached(priority: .utility) {
                var inventory = await self.loadAppFilesInventory()
                guard !Task.isCancelled, inventory.appFileIndex != nil else { return inventory }
                inventory.identifierLinks = links
                if !Task.isCancelled {
                    let warnings = sessionWarnings + inventory.warnings
                    await MainActor.run {
                        if !self.cancellationRequested {
                            self.scanStatus = "2 of 3: Checking background services…"
                            self.scanWarnings = warnings
                        }
                    }
                    inventory.launchReferences = LaunchReference.scan(roots: launchRoots)
                }
                if !Task.isCancelled {
                    await MainActor.run {
                        if !self.cancellationRequested {
                            self.scanStatus = "3 of 3: Checking files open in running processes…"
                        }
                    }
                    inventory.indexOpenFiles(OpenFileUse.snapshot(), roots: roots)
                }
                return inventory
            }
            inventoryTask = inventoryWork
            let inventory = await inventoryWork.value
            inventoryTask = nil
            if !cancellationRequested, inventory.appFileIndex != nil {
                session.inventory = inventory
                appFilesInventory = inventory
                session.warnings += inventory.warnings
                scanWarnings = session.warnings
            }
            isScanningApps = false
        }
        while session.locationIndex < session.locations.count, !cancellationRequested,
              let inventory = session.inventory, inventory.appFileIndex != nil {
            let index = session.locationIndex
            let location = session.locations[index]
            let locationCount = session.locations.count
            scanStatus = "Inspecting: \(location.path.url.path)"
            let previous = session.history
            let threshold = session.thresholdDays
            let completed = session.completedPaths
            let existingPaths = Set(fossils.map { $0.url.standardizedFileURL.path })
            let locationWork = Task.detached(priority: .utility) {
                await FossilScanner.scanLocation(location, inventory: inventory, history: previous, thresholdDays: threshold, skipping: completed) { item, position, total in
                    await MainActor.run {
                        let path = item.url.standardizedFileURL.path
                        if existingPaths.contains(path),
                           let index = self.fossils.firstIndex(where: { $0.url.standardizedFileURL.path == path }) {
                            self.fossils[index] = item
                        } else {
                            self.fossils.append(item)
                        }
                        self.totalScannedItems = self.fossils.count
                        self.scanProgress = (Double(index) + Double(position) / Double(max(1, total))) / Double(max(1, locationCount))
                    }
                }
            }
            locationTask = locationWork
            let report = await locationWork.value
            locationTask = nil
            session.warnings += report.warnings
            scanWarnings = session.warnings
            for (path, record) in report.records { session.history.records[path] = record }
            session.completedPaths.formUnion(report.completedPaths)
            if report.finished {
                session.locationIndex += 1
                scanProgress = Double(session.locationIndex) / Double(max(1, session.locations.count))
            }
            await Task.yield()
        }
        if cancellationRequested {
            pausedSession = session
            hasPausedScan = true
            scanWarnings.append("Scan paused. Inspected results are retained. Resume continues this session; absence evidence is saved only after completion.")
        } else if saveHistory {
            do {
                try session.history.save()
            } catch {
                scanWarnings.append("Scan history could not be saved: \(error.localizedDescription)")
            }
        }
        fossils.sort {
            if ($0.status == .orphan) != ($1.status == .orphan) { return $0.status == .orphan }
            return $0.fileSize > $1.fileSize
        }
        scanStatus = cancellationRequested ? "Paused: \(fossils.count) items retained" : "\(fossils.count) items inspected, \(orphanCount) likely orphaned"
        if !cancellationRequested { scanProgress = 1 }
        hasScanned = true
    }

    func cancelScan() {
        guard isScanning, !cancellationRequested else { return }
        cancellationRequested = true
        scanStatus = "Stopping and keeping inspected items..."
        inventoryTask?.cancel()
        if isScanningApps, appDiscoveryTask != nil { invalidateAppInventory() }
        locationTask?.cancel()
    }

    func refreshStartupAccess() async {
        let work = Task.detached(priority: .utility) { Self.findRestrictedScanPath() }
        restrictedStartupPath = await work.value
    }

    nonisolated private static func findRestrictedScanPath() -> String? {
        let fm = FileManager.default
        let library = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        for directory in ["Containers", "Group Containers"] {
            let root = library.appendingPathComponent(directory)
            do {
                let entries = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
                let candidates = entries.filter { !InstalledAppScanner.isAppleOwnedFolder(name: $0.lastPathComponent) }
                for entry in candidates.sorted(by: { $0.path < $1.path }).prefix(12) {
                    guard let type = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                          type.isDirectory == true, type.isSymbolicLink == false else { continue }
                    let metadata = entry.appendingPathComponent(".com.apple.containermanagerd.metadata.plist")
                    do {
                        let handle = try FileHandle(forReadingFrom: metadata)
                        try handle.close()
                    } catch {
                        if isPermissionError(error as NSError) { return entry.path }
                    }
                }
            } catch {
                if isPermissionError(error as NSError) { return root.path }
            }
        }
        return nil
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    func addAppLocation() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add App Location"
        if panel.runModal() == .OK {
            additionalAppPaths = Array(Set(additionalAppPaths + panel.urls.map { $0.standardizedFileURL.path })).sorted()
        }
    }

    // MARK: - Scan Locations
    
    struct ScanLocation {
        let path: ScanPath
        let category: FossilCategory
        let recursive: Bool
        
        struct ScanPath {
            let url: URL
        }
    }
    
    private func buildScanLocations() -> [ScanLocation] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let library = home.appendingPathComponent("Library")
        
        return [
            ScanLocation(
                path: .init(url: library.appendingPathComponent("Application Support")),
                category: .applicationSupport,
                recursive: false
            ),
            ScanLocation(
                path: .init(url: library.appendingPathComponent("Application Scripts")),
                category: .applicationScripts,
                recursive: false
            ),
            ScanLocation(
                path: .init(url: library.appendingPathComponent("LaunchAgents")),
                category: .launchAgents,
                recursive: false
            ),
            ScanLocation(
                path: .init(url: URL(fileURLWithPath: "/Library/LaunchAgents")),
                category: .launchAgents,
                recursive: false
            ),
            ScanLocation(
                path: .init(url: URL(fileURLWithPath: "/Library/LaunchDaemons")),
                category: .launchDaemons,
                recursive: false
            ),
            ScanLocation(
                path: .init(url: library.appendingPathComponent("Preferences")),
                category: .preferences,
                recursive: false
            ),
            ScanLocation(
                path: .init(url: library.appendingPathComponent("Preferences/ByHost")),
                category: .preferences,
                recursive: false
            ),
            ScanLocation(
                path: .init(url: library.appendingPathComponent("Caches")),
                category: .caches,
                recursive: false
            ),
            ScanLocation(
                path: .init(url: library.appendingPathComponent("Containers")),
                category: .containers,
                recursive: false
            ),
            ScanLocation(
                path: .init(url: library.appendingPathComponent("Group Containers")),
                category: .groupContainers,
                recursive: false
            ),
            ScanLocation(
                path: .init(url: library.appendingPathComponent("Saved Application State")),
                category: .savedState,
                recursive: false
            ),
            ScanLocation(
                path: .init(url: library.appendingPathComponent("Logs")),
                category: .logs,
                recursive: false
            ),
        ]
    }
    
    // MARK: - Scan a location
    
    struct ScanReport {
        var completedPaths: Set<String> = []
        var finished = true
        var records: [String: FossilHistoryRecord] = [:]
        var warnings: [String] = []
    }

    nonisolated private static func scanLocation(
        _ location: ScanLocation,
        inventory: InstalledAppScanner.Inventory,
        history: FossilHistory,
        thresholdDays: Int,
        skipping: Set<String>,
        progress: @Sendable (FossilItem, Int, Int) async -> Void
    ) async -> ScanReport {
        var report = ScanReport()
        let fm = FileManager.default
        let root = location.path.url
        let contents: [URL]
        do {
            contents = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        } catch {
            let failure = error as NSError
            if failure.domain == NSCocoaErrorDomain,
               [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code) {
                return report
            }
            report.warnings.append("Could not scan \(root.path): \(error.localizedDescription)")
            return report
        }
        let analyzer = FossilAnalyzer(inventory: inventory, scanRoot: root, packageIDs: PackagePathEvidence.packageIDs)
        for (position, url) in contents.sorted(by: { $0.path < $1.path }).enumerated() {
            if Task.isCancelled { report.finished = false; break }
            let path = url.standardizedFileURL.path
            if skipping.contains(path) { continue }
            if location.category == .preferences && url.lastPathComponent == "ByHost" { continue }
            if url.lastPathComponent == ".DS_Store" || InstalledAppScanner.isAppleOwnedFolder(name: url.lastPathComponent) { continue }
            let inspection = FossilInspection.read(url)
            let result = analyzer.assess(url: url, category: location.category, inspection: inspection, previous: history.records[url.standardizedFileURL.path], thresholdDays: thresholdDays)
            if !Task.isCancelled {
                if let record = result.history { report.records[path] = record }
                report.completedPaths.insert(path)
            } else {
                report.finished = false
            }
            let item = FossilItem(
                url: url,
                category: location.category,
                status: result.status,
                bundleIdentifier: result.bundleID,
                matchedAppName: result.owners.isEmpty ? nil : Array(Set(result.owners.map { $0.name })).sorted().joined(separator: ", "),
                fileSize: inspection.size,
                lastModified: inspection.latestModification,
                lastOpened: inspection.lastOpened,
                creationDate: inspection.creationDate,
                risk: result.risk,
                evidence: result.evidence,
                attributionReason: result.attributionReason,
                ownerCandidates: result.candidates,
                dataKind: result.dataKind,
                latestActivity: inspection.latestActivity,
                inspectionComplete: inspection.complete
            )
            await progress(item, position + 1, contents.count)
        }
        if Task.isCancelled { report.finished = false }
        return report
    }

    @discardableResult
    func moveToTrash(_ fossil: FossilItem) -> Bool {
        do {
            try Self.trashWithSystemAuthorization(fossil.url)
            fossil.action = .trashed
            fossils.removeAll { $0.id == fossil.id }
            return true
        } catch {
            if (error as NSError).code != NSUserCancelledError || (error as NSError).domain != NSCocoaErrorDomain {
                let alert = NSAlert()
                alert.messageText = "Could Not Move to Trash"
                alert.informativeText = "\(fossil.name)\n\n\(error.localizedDescription)"
                alert.alertStyle = .warning
                alert.runModal()
            }
            return false
        }
    }

    nonisolated private static func trashWithSystemAuthorization(_ url: URL) throws {
        let fm = FileManager.default
        do {
            try fm.trashItem(at: url, resultingItemURL: nil)
            return
        } catch {
            guard isPermissionError(error as NSError) else { throw error }
        }

        let trash = fm.homeDirectoryForCurrentUser.appendingPathComponent(".Trash", isDirectory: true)
        let folder = trash.appendingPathComponent("MacFossils-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let destination = folder.appendingPathComponent(url.lastPathComponent)
        var moved = false
        defer {
            if !moved, (try? fm.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
                try? fm.removeItem(at: folder)
            }
        }
        let script = """
        on run argv
            try
                do shell script "/bin/mv -n " & quoted form of (item 1 of argv) & " " & quoted form of (item 2 of argv) with administrator privileges
                return "moved"
            on error errorMessage number errorNumber
                if errorNumber is -128 then return "cancelled"
                error errorMessage number errorNumber
            end try
        end run
        """
        let output = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script, url.path, destination.path]
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if message == "cancelled" { throw CocoaError(.userCancelled) }
        moved = fm.fileExists(atPath: destination.path)
            || (try? fm.destinationOfSymbolicLink(atPath: destination.path)) != nil
        guard process.terminationStatus == 0, moved,
              !fm.fileExists(atPath: url.path),
              (try? fm.destinationOfSymbolicLink(atPath: url.path)) == nil else {
            let detail = message.isEmpty || message == "moved" ? "macOS could not move the selected item to Trash." : message
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                          userInfo: [NSLocalizedDescriptionKey: detail])
        }
    }

    nonisolated private static func isPermissionError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain,
           [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(error.code) { return true }
        if error.domain == NSPOSIXErrorDomain,
           [Int(EACCES), Int(EPERM)].contains(error.code) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { return isPermissionError(underlying) }
        return false
    }

    func applyTag(_ fossil: FossilItem, tagColor: FinderTagColor) {
        do {
            try (fossil.url as NSURL).setResourceValue(
                [tagColor.finderTagName],
                forKey: .tagNamesKey
            )
            fossil.action = .tagged(tagColor.nsColor)
        } catch {
            print("Tagging error: \(error)")
        }
    }
    
    func moveMultipleToTrash(_ items: [FossilItem]) {
        for item in items {
            if !moveToTrash(item) { break }
        }
    }
    
    func applyTagToMultiple(_ items: [FossilItem], tagColor: FinderTagColor) {
        for item in items { applyTag(item, tagColor: tagColor) }
    }
    
    func revealInFinder(_ fossil: FossilItem) {
        NSWorkspace.shared.selectFile(fossil.url.path, inFileViewerRootedAtPath: fossil.url.deletingLastPathComponent().path)
    }
    

}
