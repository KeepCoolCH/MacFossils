import SwiftUI

struct FossilRowView: View {
    @ObservedObject var fossil: FossilItem
    @EnvironmentObject var scanner: FossilScanner
    @State private var isHovering = false
    @State private var showTagPicker = false
    @State private var showTrashConfirm = false
    
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: fossil.recommendation.icon)
                .foregroundStyle(Color(fossil.recommendation.color))
                .font(.system(size: 12))
                .frame(width: 16)
                .accessibilityLabel(fossil.recommendation.rawValue)
            
            Image(systemName: fossil.category.systemIcon)
                .foregroundStyle(Color(fossil.category.color))
                .frame(width: 20)
            
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(fossil.name)
                        .font(.body)
                        .lineLimit(1)
                    
                    if fossil.status == .orphan {
                        Text("LIKELY ORPHAN")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.red.opacity(0.15))
                            .foregroundStyle(.red)
                            .cornerRadius(3)
                    }
                    if let appName = fossil.matchedAppName,
                              fossil.status == .installed || fossil.status == .referenced {
                        Text(fossil.status == .referenced ? "Related to \(appName)" : "→ \(appName)")
                            .font(.system(size: 9, weight: .medium))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.15))
                            .foregroundStyle(.green)
                            .lineLimit(1)
                            .cornerRadius(3)
                    } else if let candidate = keepCandidate ?? fossil.ownerCandidates.first {
                        Text(candidateLabel(candidate))
                            .font(.caption2)
                            .foregroundStyle(keepCandidate == nil ? .orange : .green)
                            .lineLimit(1)
                    }
                    
                    if case .tagged(let color) = fossil.action {
                        Circle()
                            .fill(Color(color))
                            .frame(width: 10, height: 10)
                    }
                }
                
                HStack(spacing: 8) {
                    Text(fossil.recommendation.rawValue + " · " + (fossil.attributionReason ?? fossil.recommendationReason))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if let days = fossil.daysSinceLastUse {
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(days > 365 ? "\(days / 365)y \(days % 365)d ago" : "\(days)d ago")
                            .font(.caption)
                            .foregroundStyle(days > 180 ? .orange : .secondary)
                    }
                }
            }
            
            Spacer()
            
            Text(fossil.formattedSize)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 70, alignment: .trailing)
            
            if isHovering || showTrashConfirm {
                HStack(spacing: 4) {
                    Button {
                        scanner.revealInFinder(fossil)
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Show in Finder")
                    
                    Button {
                        showTagPicker = true
                    } label: {
                        Image(systemName: "tag.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.blue)
                    .help("Tag with color")
                    .popover(isPresented: $showTagPicker) {
                        TagActionView(fossil: fossil)
                            .environmentObject(scanner)
                    }
                    
                    Button(role: .destructive) {
                        showTrashConfirm = true
                    } label: {
                        Image(systemName: "trash.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                    .help("Move to Trash")
                }
                .transition(.opacity.combined(with: .scale(scale: 0.8)))
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .confirmationDialog(
            "Move '\(fossil.name)' to Trash?",
            isPresented: $showTrashConfirm,
            titleVisibility: .visible
        ) {
            Button("Move to Trash", role: .destructive) {
                scanner.moveToTrash(fossil)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The item will be moved to Trash. You can restore it from there.")
        }
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovering = hovering
            }
        }
    }

    private var keepCandidate: String? {
        guard fossil.status == .referenced else { return nil }
        if fossil.attributionReason == "Origin corroborated by service path" {
            return fossil.ownerCandidates.first { $0.hasSuffix(" (service path)") }
        }
        if fossil.attributionReason == "Same signing team; exact app unconfirmed" {
            return fossil.ownerCandidates.first { $0.hasSuffix(" (same signing team only)") }
        }
        if fossil.attributionReason == "Vendor match with installed apps" {
            return fossil.ownerCandidates.first { $0.hasSuffix(" (vendor match only)") }
        }
        if fossil.attributionReason == "Homebrew is installed" {
            return fossil.ownerCandidates.first { $0.hasSuffix(" (installed tool)") }
        }
        return nil
    }

    private func candidateLabel(_ candidate: String) -> String {
        let labels = [
            (" (installed tool)", "Installed tool"),
            (" (service path)", "Origin"),
            (" (identifier namespace)", "Vendor hint"),
            (" (vendor match only)", "Vendor hint"),
            (" (same signing team only)", "Same signing team"),
            (" (exact name match)", "Exact name match"),
            (" (log name match)", "Log name match"),
            (" (matching subfolder name)", "Subfolder name match"),
            (" (previously associated)", "Previously associated"),
            (" (possible component)", "Related bundle ID"),
            (" (indexed path match)", "Indexed name match"),
            (" (installation receipt)", "Installation receipt"),
            (" (conflicting evidence)", "Conflicting evidence")
        ]
        for (suffix, label) in labels where candidate.hasSuffix(suffix) {
            return label + ": " + candidate.dropLast(suffix.count)
        }
        return "Possible: " + candidate
    }

}
