import SwiftUI

@main
struct MacFossilsApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var updates = AppUpdateController.shared
    @StateObject private var scanner = FossilScanner()
    
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(scanner)
                .frame(minWidth: 1500, minHeight: 700)
                .task { _ = await scanner.loadAppFilesInventory() }
                .task { await scanner.refreshStartupAccess() }
                .onAppear { updates.start() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active, scanner.restrictedStartupPath != nil {
                        Task { await scanner.refreshStartupAccess() }
                    }
                }
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                Button("Check for App Updates…") { updates.check() }
                    .disabled(updates.checking)
                Divider()
                Button("Start Scan") {
                    Task { await scanner.startScan() }
                }
                .keyboardShortcut("r", modifiers: .command)
            }
        }
        
        Settings {
            SettingsView()
                .environmentObject(scanner)
        }
    }
}
