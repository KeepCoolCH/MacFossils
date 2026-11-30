import SwiftUI

struct SidebarView: View {
    @EnvironmentObject var scanner: FossilScanner
    @Binding var showAppFiles: Bool
    @ObservedObject private var updates = AppUpdateController.shared
    
    private let iconColumnWidth: CGFloat = 18
    private let valueColumnWidth: CGFloat = 64
    private let minSidebarWidth: CGFloat = 300
    @State private var measuredWidth: CGFloat = 300
    
    private var liveTotalCount: Int {
        scanner.isScanning ? scanner.totalScannedItems : scanner.fossils.count
    }
    
    private var versionLabel: String? {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              !version.isEmpty else { return nil }
        if let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String, !build.isEmpty {
            return "Version \(version) (\(build))"
        }
        return "Version \(version)"
    }

    var body: some View {
        List(selection: $scanner.selectedCategory) {
            Section {
                Button {
                    showAppFiles = true
                } label: {
                    Label {
                        HStack {
                            Text("Installed Apps")
                            Spacer()
                            Text(scanner.removableAppCount.formatted())
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: valueColumnWidth, alignment: .trailing)
                        }
                    } icon: {
                        Image(systemName: "square.stack.3d.up")
                            .frame(width: iconColumnWidth)
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, 4)
                    .padding(.trailing, 8)
                    .font(.callout)
                    .readWidth()
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))
            }

            Section {
                let totalSize = scanner.fossils.reduce(0) { $0 + $1.fileSize }
                VStack(alignment: .leading, spacing: 8) {
                    SummaryRow(
                        icon: "exclamationmark.triangle.fill",
                        color: .red,
                        label: "Orphans",
                        value: "\(scanner.orphanCount)",
                        isDimmed: scanner.orphanCount == 0,
                        iconColumnWidth: iconColumnWidth,
                        valueColumnWidth: valueColumnWidth
                    )
                    SummaryRow(
                        icon: "folder.fill",
                        color: .blue,
                        label: "Total",
                        value: "\(liveTotalCount)",
                        isDimmed: liveTotalCount == 0,
                        iconColumnWidth: iconColumnWidth,
                        valueColumnWidth: valueColumnWidth
                    )
                    SummaryRow(
                        icon: "internaldrive.fill",
                        color: .green,
                        label: "Size",
                        value: FossilItem.formatSize(totalSize),
                        isDimmed: totalSize == 0,
                        iconColumnWidth: iconColumnWidth,
                        valueColumnWidth: valueColumnWidth
                    )
                }
                .padding(.vertical, 4)
                .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 8))
            } header: {
                Text("Summary")
            }
            
            Section {
                Label {
                    HStack {
                        Text("All Categories")
                        Spacer()
                        if liveTotalCount > 0 {
                            Text("\(liveTotalCount)")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: valueColumnWidth, alignment: .trailing)
                        }
                    }
                } icon: {
                    Image(systemName: "tray.2.fill")
                        .frame(width: iconColumnWidth, alignment: .center)
                }
                .contentShape(Rectangle())
                .padding(.vertical, 4)
                .padding(.trailing, 8)
                .font(.callout)
                .opacity(liveTotalCount == 0 ? 0.45 : 1)
                .readWidth()
                .listRowBackground(
                    Group {
                        if liveTotalCount > 0 && scanner.selectedCategory == nil && scanner.cleanupFilter == nil && !scanner.showOldUnassigned {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.accentColor.opacity(0.15))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                        } else {
                            Color.clear
                        }
                    }
                )
                .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))
                .onTapGesture {
                    scanner.selectedCategory = nil
                    scanner.cleanupFilter = nil
                    scanner.showOldUnassigned = false
                }
                
                let categoryCounts = scanner.categoryCounts
                ForEach(FossilCategory.allCases) { category in
                    let count = categoryCounts[category] ?? 0
                    Label {
                        HStack {
                            Text(category.rawValue)
                            Spacer()
                            Text("\(count)")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: valueColumnWidth, alignment: .trailing)
                        }
                    } icon: {
                        Image(systemName: category.systemIcon)
                            .foregroundStyle(Color(category.color))
                            .frame(width: iconColumnWidth, alignment: .center)
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, 4)
                    .padding(.trailing, 8)
                    .font(.callout)
                    .opacity(count == 0 ? 0.45 : 1)
                    .readWidth()
                    .listRowBackground(
                        Group {
                            if scanner.selectedCategory == category {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.accentColor.opacity(0.15))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                            } else {
                                Color.clear
                            }
                        }
                    )
                    .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))
                    .onTapGesture {
                        scanner.selectedCategory = category
                        scanner.cleanupFilter = nil
                        scanner.showOldUnassigned = false
                    }
                }
            } header: {
                Text("Categories")
            }
            
            Section {
                Button {
                    scanner.selectedCategory = nil
                    scanner.cleanupFilter = nil
                    scanner.showOldUnassigned = true
                } label: {
                    Label {
                        HStack {
                            Text("Old Unassigned Data")
                            Spacer()
                            Text(scanner.oldUnassignedCount.formatted())
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: valueColumnWidth, alignment: .trailing)
                        }
                    } icon: {
                        Image(systemName: "clock.badge.questionmark")
                            .frame(width: iconColumnWidth)
                    }
                    .contentShape(Rectangle())
                    .padding(.trailing, 8)
                    .font(.callout)
                }
                .buttonStyle(.plain)
                .opacity(scanner.oldUnassignedCount == 0 ? 0.45 : 1)
                .listRowBackground(scanner.showOldUnassigned ? Color.accentColor.opacity(0.15) : Color.clear)
                .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                .help("Show older items with no confirmed installed owner")
                ForEach(CleanupRecommendation.allCases, id: \.self) { recommendation in
                    let count = scanner.fossils.filter { $0.recommendation == recommendation }.count
                    Button {
                        scanner.selectedCategory = nil
                        scanner.showOldUnassigned = false
                        scanner.cleanupFilter = recommendation
                    } label: {
                        HStack {
                            Image(systemName: recommendation.icon)
                                .foregroundStyle(Color(recommendation.color))
                                .frame(width: iconColumnWidth)
                            Text(recommendation.rawValue)
                            Spacer()
                            Text(count.formatted())
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: valueColumnWidth, alignment: .trailing)
                        }
                        .contentShape(Rectangle())
                        .padding(.trailing, 8)
                        .font(.callout)
                    }
                    .buttonStyle(.plain)
                    .opacity(count == 0 ? 0.45 : 1)
                    .listRowBackground(scanner.cleanupFilter == recommendation ? Color.accentColor.opacity(0.15) : Color.clear)
                    .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                    .help("Show only items with this recommendation")
                }
            } header: {
                Text("Cleanup Recommendations")
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let versionLabel {
                VStack(spacing: 0) {
                    Divider()
                    HStack(spacing: 8) {
                        Text(versionLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if updates.checking {
                            ProgressView().controlSize(.small)
                                .accessibilityLabel("Checking for updates")
                        }
                        Button("Check for Updates") { updates.check() }
                            .controlSize(.small)
                            .disabled(updates.checking)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .background {
                    Color(nsColor: .windowBackgroundColor)
                        .overlay(Color.primary.opacity(0.06))
                }
            }
        }
        .onPreferenceChange(SidebarWidthPreferenceKey.self) { value in
            if value > measuredWidth {
                measuredWidth = value
            }
        }
        .frame(minWidth: minSidebarWidth, idealWidth: max(minSidebarWidth, measuredWidth))
    }
}

struct SummaryRow: View {
    let icon: String
    let color: NSColor
    let label: String
    let value: String
    let isDimmed: Bool
    let iconColumnWidth: CGFloat
    let valueColumnWidth: CGFloat
    
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(Color(color))
                .frame(width: iconColumnWidth, alignment: .center)
            Text(label)
                .foregroundStyle(.secondary)
                .font(.callout)
                .frame(width: 110, alignment: .leading)
            Spacer(minLength: 6)
            Text(value)
                .font(.callout.monospacedDigit())
                .frame(width: valueColumnWidth, alignment: .trailing)
        }
        .padding(.trailing, 8)
        .padding(.vertical, 2)
        .opacity(isDimmed ? 0.45 : 1)
        .font(.callout)
        .readWidth()
    }
}

private struct SidebarWidthPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 240
    
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct ReadWidthModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.background(
            GeometryReader { proxy in
                Color.clear
                    .preference(key: SidebarWidthPreferenceKey.self, value: proxy.size.width)
            }
        )
    }
}

private extension View {
    func readWidth() -> some View {
        modifier(ReadWidthModifier())
    }
}
