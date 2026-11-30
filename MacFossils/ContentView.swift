import SwiftUI

struct ContentView: View {
    @EnvironmentObject var scanner: FossilScanner
    @State private var selectedFossil: FossilItem? = nil
    @State private var showAppFiles = false
    
    var body: some View {
        NavigationSplitView {
            SidebarView(showAppFiles: $showAppFiles)
        } content: {
            FossilListView(selectedFossil: $selectedFossil)
                .padding(.leading, 8)
                .padding(.top, 4)
                .navigationSplitViewColumnWidth(min: 600, ideal: 700, max: 800)
        } detail: {
            Group {
                if let fossil = selectedFossil {
                    DetailView(fossil: fossil)
                } else {
                    EmptyDetailView()
                }
            }
            .navigationSplitViewColumnWidth(min: 600, ideal: 700, max: 800)
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button(action: { Task { await scanner.startScan() } }) {
                    Label(scanner.isScanning ? "Scanning..." : scanner.hasPausedScan ? "New Scan" : "Start Scan", systemImage: "arrow.clockwise")
                }
                .disabled(scanner.isScanning)
                if scanner.hasPausedScan && !scanner.isScanning {
                    Button { Task { await scanner.resumeScan() } } label: {
                        Label("Resume Scan", systemImage: "play.circle.fill")
                    }
                    .help("Continue the paused scan in this app session")
                }
                if scanner.isScanning {
                    Button(action: scanner.cancelScan) {
                        Label(scanner.cancellationRequested ? "Stopping..." : "Stop Scan", systemImage: "stop.circle.fill")
                    }
                    .disabled(scanner.cancellationRequested)
                    .help("Stop scanning and keep all results found so far")
                }
                HStack(spacing: 6) {
                    Image(systemName: "fossil.shell")
                        .font(.system(size: 14))
                        .foregroundStyle(.tertiary)
                    Text("MacFossils")
                        .font(.headline)
                }
                .padding(.trailing, 8)
                
                .disabled(scanner.isScanning)
                
                if scanner.isScanningApps {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.trailing, 8)
                        .accessibilityLabel(scanner.displayedScanStatus)
                } else if scanner.isScanning {
                    ProgressView(value: scanner.scanProgress)
                        .frame(width: 180)
                        .padding(.trailing, 8)
                }
            }
            
            ToolbarItemGroup(placement: .primaryAction) {
                if !scanner.fossils.isEmpty {
                    Text("\(scanner.filteredFossils.count) items · \(FossilItem.formatSize(scanner.totalSize))")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                        .padding(.horizontal, 10)
                }
            }
        }
        .sheet(isPresented: $showAppFiles) {
            AppFilesView().environmentObject(scanner)
        }
        .onChange(of: scanner.selectedCategory) {
            selectedFossil = nil
        }
        .onChange(of: scanner.cleanupFilter) {
            selectedFossil = nil
        }
        .onChange(of: selectedFossil.map { scanner.fossils.contains($0) }) { _, isPresent in
            if isPresent == false { selectedFossil = nil }
        }
        .onChange(of: scanner.showOldUnassigned) {
            selectedFossil = nil
        }
        .navigationTitle("")
    }
}

struct AppFilesView: View {
    @EnvironmentObject private var scanner: FossilScanner
    @Environment(\.dismiss) private var dismiss
    @State private var inventory: InstalledAppScanner.Inventory?
    @State private var selectedApp: InstalledAppScanner.InstalledApp?
    @State private var query = ""
    @State private var matches: [AppFileMatch] = []
    @State private var displayedApp: InstalledAppScanner.InstalledApp?
    @State private var searching = false
    @State private var pathsChecked = false
    @State private var selectedPaths: Set<String> = []
    @State private var offeredPaths: Set<String> = []
    @State private var removalPaths: Set<String> = []
    @State private var confirmingRemoval = false
    @State private var removing = false
    @State private var removalMessage: String?

    private var dataIsShared: Bool {
        guard let selectedApp, let inventory else { return false }
        return inventory.apps.contains { app in
            app.url != selectedApp.url && app.bundleID.caseInsensitiveCompare(selectedApp.bundleID) == .orderedSame
                && FileManager.default.fileExists(atPath: app.url.path)
        }
    }

    private var apps: [InstalledAppScanner.InstalledApp] {
        let apps = inventory?.apps ?? scanner.discoveredApps
        return apps.filter(FossilScanner.canTrashApp).filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)
            || $0.bundleID.localizedCaseInsensitiveContains(query) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Installed Apps").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(removing)
            }
            .padding()
            Divider()
            if inventory == nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Reading installed apps…").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(10)
            }
            Group {
                HStack(spacing: 0) {
                    VStack(spacing: 8) {
                        TextField("Search installed apps", text: $query).padding([.top, .horizontal], 10)
                        List(apps, id: \.self, selection: $selectedApp) { app in
                            HStack(spacing: 8) {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path))
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 28, height: 28)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(app.name)
                                    Text(app.bundleID).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .tag(app)
                        }
                    }
                    .frame(width: 260)
                    .disabled(removing)
                    Divider()
                    results
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if let selectedApp {
                    Divider()
                    HStack {
                        if removing {
                            ProgressView().controlSize(.small)
                        }
                        Text(removalStatus(for: selectedApp))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Move App to Trash…", role: .destructive) {
                            removalPaths = displayedApp == selectedApp ? selectedPaths : []
                            confirmingRemoval = true
                        }
                        .disabled(removing || !FossilScanner.canTrashApp(selectedApp))
                    }
                    .padding(12)
                }
                if let inventory, !inventory.warnings.isEmpty {
                    DisclosureGroup("App discovery notices (\(inventory.warnings.count))") {
                        ScrollView {
                            Text(inventory.warnings.joined(separator: "\n"))
                                .font(.caption)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 90)
                    }
                    .padding(10)
                }
            }
        }
        .frame(width: 830, height: 580)
        .interactiveDismissDisabled(removing)
        .confirmationDialog("Move \(selectedApp?.name ?? "the app") to Trash?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button("Move to Trash", role: .destructive) {
                if let selectedApp {
                    let paths = removalPaths
                    removing = true
                    Task {
                        let result = await scanner.uninstallApp(selectedApp, selectedPaths: paths, inventory: inventory)
                        if result.appTrashed {
                            self.inventory?.apps.removeAll { $0 == selectedApp }
                            self.selectedApp = nil
                            removalMessage = "Moved \(selectedApp.name) and \(result.trashedPaths.count) associated paths to Trash."
                        } else {
                            removalMessage = "The application remains installed."
                        }
                        if !result.failures.isEmpty {
                            removalMessage = [removalMessage ?? "", result.failures.joined(separator: "\n")].joined(separator: "\n\n")
                        }
                        removing = false
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let paths = removalPaths.sorted()
            Text(paths.isEmpty ? "Only the application will be moved to Trash." : "The application and these paths will be moved to Trash:\n" + paths.joined(separator: "\n"))
        }
        .alert("Uninstall Result", isPresented: Binding(
            get: { removalMessage != nil },
            set: { if !$0 { removalMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(removalMessage ?? "")
        }
        .task {
            let loaded = await scanner.loadAppFilesInventory()
            if !Task.isCancelled { inventory = loaded }
        }
        .task(id: AppSelection(app: selectedApp, inventoryReady: inventory != nil)) {
            guard !Task.isCancelled else { return }
            if displayedApp != selectedApp {
                displayedApp = selectedApp
                matches = []
                selectedPaths = []
                offeredPaths = []
                pathsChecked = false
            }
            guard let selectedApp else {
                searching = false
                return
            }
            searching = true
            scanner.beginSelectedAppPathSearch()
            defer { scanner.endSelectedAppPathSearch() }
            if inventory == nil, matches.isEmpty {
                let immediate = await scanner.appFiles(for: selectedApp, inventory: nil, quick: true)
                guard !Task.isCancelled else { return }
                matches = immediate
                pathsChecked = true
            }
            let found = await scanner.appFiles(for: selectedApp, inventory: inventory)
            if !Task.isCancelled {
                matches = found
                pathsChecked = true
                let eligible = inventory != nil && !dataIsShared
                    ? Set(found.filter(\.canSelectForTrash).map(\.id))
                    : []
                selectedPaths.formIntersection(eligible)
                selectedPaths.formUnion(eligible.subtracting(offeredPaths))
                offeredPaths = eligible
                searching = false
            }
        }
    }

    private func removalStatus(for app: InstalledAppScanner.InstalledApp) -> String {
        if !FossilScanner.canTrashApp(app) { return "This app cannot be removed here." }
        if scanner.isScanning { return "Uninstalling will pause the current scan." }
        if displayedApp != app || !pathsChecked { return "Checking associated paths. You can remove the app now." }
        if inventory == nil { return "You can remove the app now. Associated data becomes selectable after app discovery." }
        if searching { return "Checking additional paths…" }
        if dataIsShared { return "Another installed copy shares this app’s data." }
        return "\(selectedPaths.count) associated paths selected"
    }

    private struct AppSelection: Equatable {
        let app: InstalledAppScanner.InstalledApp?
        let inventoryReady: Bool
    }

    @ViewBuilder
    private var results: some View {
        if selectedApp == nil {
            ContentUnavailableView("Select an App", systemImage: "app.dashed")
        } else if displayedApp != selectedApp || (matches.isEmpty && (searching || inventory == nil)) {
            ProgressView("Checking app paths…")
        } else if matches.isEmpty {
            ContentUnavailableView("No Matching Paths", systemImage: "folder.badge.questionmark")
        } else {
            List(matches) { match in
                HStack(alignment: .top) {
                    if inventory != nil && !searching && match.canSelectForTrash && !dataIsShared {
                        Toggle("Include \(match.url.lastPathComponent) in uninstall", isOn: Binding(
                            get: { selectedPaths.contains(match.id) },
                            set: { include in
                                if include { selectedPaths.insert(match.id) } else { selectedPaths.remove(match.id) }
                            }
                        ))
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        .disabled(removing)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Label(match.url.lastPathComponent, systemImage: match.category.systemIcon)
                            .font(.headline)
                        Text(match.url.path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Text(match.evidence.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                    Spacer()
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([match.url])
                    }
                    .controlSize(.small)
                }
                .padding(.vertical, 4)
            }
            .listStyle(.inset)
        }
    }
}

// MARK: - Fossil List View

struct FossilListView: View {
    @EnvironmentObject var scanner: FossilScanner
    @Binding var selectedFossil: FossilItem?
    @State private var sortOrder = SortOrder.cleanupPriority
    @State private var selectedItems = Set<UUID>()
    @State private var showBulkActions = false
    
    enum SortOrder: String, CaseIterable {
        case cleanupPriority = "Cleanup priority"
        case sizeDescending = "Size (large → small)"
        case nameAscending = "Name (A → Z)"
        case lastUsedDescending = "Observed activity (oldest → newest)"
    }
    
    var sortedFossils: [FossilItem] {
        let fossils = scanner.filteredFossils
        switch sortOrder {
        case .cleanupPriority:
            return fossils.sorted {
                let order = CleanupRecommendation.allCases
                let left = order.firstIndex(of: $0.recommendation) ?? 0
                let right = order.firstIndex(of: $1.recommendation) ?? 0
                return left == right ? $0.fileSize > $1.fileSize : left < right
            }
        case .sizeDescending:
            return fossils.sorted { $0.fileSize > $1.fileSize }
        case .nameAscending:
            return fossils.sorted { $0.name < $1.name }
        case .lastUsedDescending:
            return fossils.sorted {
                let dateA = $0.latestActivity ?? Date.distantPast
                let dateB = $1.latestActivity ?? Date.distantPast
                return dateA < dateB
            }
        }
    }
    
    var body: some View {
        VStack(spacing: 0) {
            if let path = scanner.restrictedStartupPath {
                HStack {
                    Label("Access to some app data is restricted.", systemImage: "lock.shield")
                        .font(.callout)
                        .help(path)
                    Spacer()
                    Button("Open Full Disk Access Settings", action: scanner.openFullDiskAccessSettings)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            if scanner.isScanning || scanner.hasScanned {
                Text(scanner.displayedScanStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }

            if !scanner.scanWarnings.isEmpty {
                DisclosureGroup("Scan notices (\(scanner.scanWarnings.count))") {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(scanner.scanWarnings.enumerated()), id: \.offset) { _, warning in
                                Text(warning).font(.caption).textSelection(.enabled)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 120)
                }
                .padding(10)
            }

            HStack {
                SearchBar(text: $scanner.searchText)
                
                Spacer()
                
                Picker("Sort", selection: $sortOrder) {
                    ForEach(SortOrder.allCases, id: \.self) { order in
                        Text(order.rawValue).tag(order)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 220)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            
            Divider()
            
            HStack(spacing: 8) {
                FilterChip(
                    label: "Likely orphans",
                    icon: "questionmark.circle",
                    isActive: $scanner.filterOrphansOnly
                )
                FilterChip(
                    label: "No recent activity",
                    icon: "clock.badge.xmark",
                    isActive: $scanner.filterStaleOnly
                )
                FilterChip(
                    label: "Hide installed apps",
                    icon: "eye.slash",
                    isActive: $scanner.hideInstalledApps
                )
                
                if scanner.filterStaleOnly {
                    HStack(spacing: 4) {
                        Text("from")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Stepper(
                            "\(scanner.staleThresholdDays) days",
                            value: $scanner.staleThresholdDays,
                            in: 30...730,
                            step: 30
                        )
                        .labelsHidden()
                        Text("\(scanner.staleThresholdDays)d")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                
                Spacer()
                
                if !selectedItems.isEmpty {
                    Button("Bulk actions (\(selectedItems.count))") {
                        showBulkActions = true
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            
            Divider()
            
            let results = sortedFossils
            if !results.isEmpty {
                List(results, selection: $selectedFossil) { fossil in
                    FossilRowView(fossil: fossil)
                        .tag(fossil)
                        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
                }
                .listStyle(.inset)
            } else if scanner.isScanning {
                ScanningPlaceholder()
            } else if scanner.hasScanned {
                EmptyResultsView()
            } else {
                WelcomeView()
            }
        }
        .sheet(isPresented: $showBulkActions) {
            BulkActionSheet(
                count: selectedItems.count,
                items: scanner.filteredFossils.filter { selectedItems.contains($0.id) },
                onDismiss: { showBulkActions = false }
            )
            .environmentObject(scanner)
        }
    }
}

// MARK: - Welcome View

struct WelcomeView: View {
    @EnvironmentObject var scanner: FossilScanner
    
    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            
            Image(systemName: "fossil.shell")
                .font(.system(size: 64))
                .foregroundStyle(.tertiary)
                .symbolEffect(.pulse)
            
            VStack(spacing: 8) {
                Text("Welcome to MacFossils")
                    .font(.title2.bold())
                
                Text("Scan your Mac for leftovers\nfrom uninstalled apps.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            
            Button(action: { Task { await scanner.startScan() } }) {
                Label("Start Scan", systemImage: "magnifyingglass")
                    .font(.headline)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            
            Spacer()
        }
    }
}

// MARK: - Scanning Placeholder

struct ScanningPlaceholder: View {
    @EnvironmentObject var scanner: FossilScanner
    
    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView()
                .scaleEffect(1.5)
                .padding(15)
            Text(scanner.displayedScanStatus)
                .font(.headline)
            if let recommendation = scanner.cleanupFilter {
                Text("No matches for \(recommendation.rawValue) yet. The list updates as the scan continues.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Searching for app leftovers... this can take a few minutes...")
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

// MARK: - Empty Results

struct EmptyResultsView: View {
    var body: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 48))
                .foregroundStyle(.green)
            Text("No leftovers found")
                .font(.headline)
            Text("No results match your filters.")
                .foregroundStyle(.secondary)
            Spacer()
        }
    }
}

// MARK: - Empty Detail

struct EmptyDetailView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "arrow.left")
                .font(.system(size: 32))
                .foregroundStyle(.tertiary)
                .padding(15)
            Text("Select an item")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("Click an item on the left\nto see details.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }
}

// MARK: - Search Bar

struct SearchBar: View {
    @Binding var text: String
    
    var body: some View {
        HStack {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search...", text: $text)
                .textFieldStyle(.plain)
            if !text.isEmpty {
                Button(action: { text = "" }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.quaternary)
        )
        .frame(maxWidth: 240)
    }
}

// MARK: - Filter Chip

struct FilterChip: View {
    let label: String
    let icon: String
    @Binding var isActive: Bool
    
    var body: some View {
        Button(action: { isActive.toggle() }) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                Text(label)
            }
            .font(.caption)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(isActive ? Color.accentColor : Color.secondary.opacity(0.15))
            .foregroundStyle(isActive ? .white : .primary)
            .cornerRadius(20)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Bulk Action Sheet

struct BulkActionSheet: View {
    let count: Int
    let items: [FossilItem]
    let onDismiss: () -> Void
    @EnvironmentObject var scanner: FossilScanner
    
    var body: some View {
        VStack(spacing: 20) {
            Text("Bulk action for \(count) items")
                .font(.title2.bold())
            
            Text("What should happen to the selected items?")
                .foregroundStyle(.secondary)
            
            HStack(spacing: 16) {
                Button(role: .destructive) {
                    scanner.moveMultipleToTrash(items)
                    onDismiss()
                } label: {
                    Label("Move all to Trash", systemImage: "trash")
                }
                .buttonStyle(.borderedProminent)
                
                ForEach([FinderTagColor.red, .orange, .yellow, .green, .blue], id: \.self) { color in
                    Button {
                        scanner.applyTagToMultiple(items, tagColor: color)
                        onDismiss()
                    } label: {
                        Circle()
                            .fill(Color(color.nsColor))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .help("Mark with \(color.rawValue)")
                }
                
                Button("Cancel", action: onDismiss)
            }
        }
        .padding(30)
        .frame(minWidth: 400)
    }
}
