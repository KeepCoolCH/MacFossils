import Foundation
import AppKit

// MARK: - Enums

enum FossilCategory: String, CaseIterable, Identifiable {
    case applicationSupport = "Application Support"
    case applicationScripts = "Application Scripts"
    case launchAgents = "LaunchAgents"
    case launchDaemons = "LaunchDaemons"
    case preferences = "Preferences"
    case caches = "Caches"
    case containers = "Containers"
    case groupContainers = "Group Containers"
    case savedState = "Saved Application State"
    case logs = "Logs"
    case cronJobs = "Cron Jobs"
    case other = "Other"
    
    var id: String { rawValue }
    
    var systemIcon: String {
        switch self {
        case .applicationSupport: return "folder.fill"
        case .applicationScripts: return "scroll.fill"
        case .launchAgents: return "bolt.fill"
        case .launchDaemons: return "gearshape.2.fill"
        case .preferences: return "slider.horizontal.3"
        case .caches: return "internaldrive.fill"
        case .containers, .groupContainers: return "shippingbox.fill"
        case .savedState: return "clock.arrow.circlepath"
        case .logs: return "doc.text.fill"
        case .cronJobs: return "calendar.badge.clock"
        case .other: return "questionmark.folder.fill"
        }
    }
    
    var color: NSColor {
        switch self {
        case .applicationSupport: return .systemBlue
        case .applicationScripts: return .systemPurple
        case .launchAgents: return .systemOrange
        case .launchDaemons: return .systemRed
        case .preferences: return .systemTeal
        case .caches: return .systemGreen
        case .containers, .groupContainers: return .systemIndigo
        case .savedState: return .systemBrown
        case .logs: return .systemGray
        case .cronJobs: return .systemYellow
        case .other: return .secondaryLabelColor
        }
    }
}

enum FossilStatus: String {
    case orphan = "Likely orphaned"
    case installed = "Owner present"
    case unknown = "Unclear ownership"
    case referenced = "Referenced data"
}

enum FossilAction {
    case none
    case tagged(NSColor)
    case trashed
}

enum FossilRisk: String {
    case safe = "Lower risk"
    case caution = "Caution"
    case review = "Review"
    
    var color: NSColor {
        switch self {
        case .safe: return .systemGreen
        case .caution: return .systemOrange
        case .review: return .systemRed
        }
    }
    
    var icon: String {
        switch self {
        case .safe: return "checkmark.circle.fill"
        case .caution: return "exclamationmark.triangle.fill"
        case .review: return "xmark.circle.fill"
        }
    }
}

enum CleanupRecommendation: String, CaseIterable {
    case candidate = "Cleanup candidate"
    case review = "Check first"
    case keep = "Keep"
    case unclear = "Unclear"

    var icon: String {
        switch self {
        case .candidate: return "checkmark.circle.fill"
        case .review: return "exclamationmark.triangle.fill"
        case .keep: return "lock.shield.fill"
        case .unclear: return "questionmark.circle"
        }
    }

    var color: NSColor {
        switch self {
        case .candidate: return .systemGreen
        case .review: return .systemOrange
        case .keep: return .systemBlue
        case .unclear: return .secondaryLabelColor
        }
    }
}

// MARK: - FossilItem

class FossilItem: ObservableObject, Identifiable, Hashable {
    let id = UUID()
    let url: URL
    let category: FossilCategory
    var status: FossilStatus
    var bundleIdentifier: String?
    var matchedAppName: String?
    let fileSize: Int64
    let lastModified: Date?
    let lastOpened: Date?
    let lastUsed: Date?
    let creationDate: Date?
    let risk: FossilRisk
    let evidence: [String]
    let attributionReason: String?
    let ownerCandidates: [String]
    let dataKind: String
    let latestActivity: Date?
    let inspectionComplete: Bool
    
    @Published var action: FossilAction = .none
    @Published var isSelected: Bool = false
    
    // MARK: - Hashable Conformance
    
    static func == (lhs: FossilItem, rhs: FossilItem) -> Bool {
        lhs.id == rhs.id
    }
    
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
    
    var name: String { url.lastPathComponent }
    
    var recommendation: CleanupRecommendation {
        switch status {
        case .installed, .referenced: return .keep
        case .orphan: return risk == .safe ? .candidate : .review
        case .unknown:
            return [.launchAgents, .launchDaemons, .cronJobs].contains(category) ? .review : .unclear
        }
    }

    var recommendationReason: String {
        switch recommendation {
        case .candidate: return "Old temporary data from a likely orphan"
        case .keep: return status == .installed ? "An associated app is installed" : "An app, service or process references this item"
        case .unclear: return inspectionComplete ? "No confirmed owner or use" : "Content inspection was incomplete"
        case .review:
            if [.launchAgents, .launchDaemons, .cronJobs].contains(category) { return "Background job needs checking" }
            if !inspectionComplete { return "Content inspection was incomplete" }
            if [.caches, .logs, .savedState].contains(category) && risk == .caution { return "Check recent activity or linked files" }
            return "May contain settings or user data"
        }
    }

    var removalConsequence: String {
        switch category {
        case .caches: return "An app may rebuild cache data and run more slowly at first."
        case .logs: return "Removing logs discards diagnostic history."
        case .savedState: return "The app may lose its saved windows or session."
        case .launchAgents, .launchDaemons, .cronJobs: return "Removing this configuration can stop a background task from starting again."
        case .preferences: return "The app may revert to its default settings."
        case .applicationScripts: return "Scripts stored here may become unavailable to the app."
        default: return "Removing this item may discard settings, profiles or files an app needs."
        }
    }

    var daysSinceLastUse: Int? {
        guard let date = latestActivity else { return nil }
        return Calendar.current.dateComponents([.day], from: date, to: Date()).day
    }
    
    static func formatSize(_ bytes: Int64) -> String {
        bytes == 0 ? "KB" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var formattedSize: String {
        (inspectionComplete ? "" : "≥ ") + Self.formatSize(fileSize)
    }
    
    var formattedLastOpened: String {
        guard let date = latestActivity else { return "Unknown" }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "en_US")
        return formatter.localizedString(for: date, relativeTo: Date())
    }
    
    var isOrphan: Bool { status == .orphan }
    
    init(url: URL,
         category: FossilCategory,
         status: FossilStatus,
         bundleIdentifier: String? = nil,
         matchedAppName: String? = nil,
         fileSize: Int64 = 0,
         lastModified: Date? = nil,
         lastOpened: Date? = nil,
         lastUsed: Date? = nil,
         creationDate: Date? = nil,
         risk: FossilRisk = .caution,
         evidence: [String] = [],
         attributionReason: String? = nil,
         ownerCandidates: [String] = [],
         dataKind: String = "Potential user data",
         latestActivity: Date? = nil,
         inspectionComplete: Bool = true) {
        self.url = url
        self.category = category
        self.status = status
        self.bundleIdentifier = bundleIdentifier
        self.matchedAppName = matchedAppName
        self.fileSize = fileSize
        self.lastModified = lastModified
        self.lastOpened = lastOpened
        self.lastUsed = lastUsed
        self.creationDate = creationDate
        self.risk = risk
        self.evidence = evidence
        self.attributionReason = attributionReason
        self.ownerCandidates = ownerCandidates
        self.dataKind = dataKind
        self.latestActivity = [latestActivity, lastOpened, lastModified].compactMap { $0 }.max()
        self.inspectionComplete = inspectionComplete
    }
}

// MARK: - Finder Tag Colors

enum FinderTagColor: String, CaseIterable, Identifiable {
    case red = "Red"
    case orange = "Orange"
    case yellow = "Yellow"
    case green = "Green"
    case blue = "Blue"
    case purple = "Purple"
    case gray = "Gray"
    
    var id: String { rawValue }
    
    var nsColor: NSColor {
        switch self {
        case .red: return .systemRed
        case .orange: return .systemOrange
        case .yellow: return .systemYellow
        case .green: return .systemGreen
        case .blue: return .systemBlue
        case .purple: return .systemPurple
        case .gray: return .systemGray
        }
    }
    
    var finderTagName: String {
        switch self {
        case .red: return "Red"
        case .orange: return "Orange"
        case .yellow: return "Yellow"
        case .green: return "Green"
        case .blue: return "Blue"
        case .purple: return "Purple"
        case .gray: return "Gray"
        }
    }
}
