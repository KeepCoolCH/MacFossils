import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var scanner: FossilScanner
    @ObservedObject private var updates = AppUpdateController.shared
    
    var body: some View {
        Form {
            Section("App Updates") {
                Toggle("Automatically check for app updates", isOn: $updates.automaticChecks)
                Text("Checks at most once a day while MacFossils is open. Download and install updates manually.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Check Now") { updates.check() }.disabled(updates.checking)
                    if updates.checking { ProgressView().controlSize(.small) }
                    if updates.available != nil {
                        Button("Open Download", action: updates.openAvailableDownload)
                    }
                }
            }

            Section {
                Button("Open Full Disk Access Settings", action: scanner.openFullDiskAccessSettings)
                HStack {
                    Text("Activity threshold (days)")
                    Spacer()
                    TextField("Days", value: $scanner.staleThresholdDays, format: .number)
                        .frame(width: 80)
                        .textFieldStyle(.roundedBorder)
                }
                .help("Filters by the latest observed modification or open date")
                
                Text("Old activity never proves that files are unused. Previously verified owners must be absent across scans for at least seven days before history can support orphaning.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Scan Options")
            }
            
            Section("Additional App Locations") {
                ForEach(scanner.additionalAppPaths, id: \.self) { path in
                    HStack {
                        Text(path).font(.caption).textSelection(.enabled)
                        Spacer()
                        Button("Remove") { scanner.additionalAppPaths.removeAll { $0 == path } }
                    }
                }
                Button("Add Folder…") { scanner.addAppLocation() }
                Text("Include custom app folders and external drives. Unavailable locations prevent absence-based conclusions. Changes apply to the next new scan.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Confirmed Identifier Links") {
                TextEditor(text: $scanner.localIdentifierLinks)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 72)
                    .accessibilityLabel("Confirmed identifier links")
                Text("Enter one confirmed link per line: old.bundle.or.helper.id = current.bundle.id. Package IDs can also appear on the left. Changes apply to the next new scan.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        }
        .formStyle(.grouped)
        .frame(width: 580, height: 650)
    }
}

#Preview {
    SettingsView()
        .environmentObject(FossilScanner())
}
