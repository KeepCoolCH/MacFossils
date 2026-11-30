import AppKit
import Combine

struct AppUpdate: Decodable, Equatable {
    let version: String
    let build: Int
    let downloadURL: URL

    static func decode(_ data: Data) throws -> AppUpdate {
        let update = try JSONDecoder().decode(AppUpdate.self, from: data)
        let parts = update.version.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
              update.version.count <= 128, update.build > 0,
              update.downloadURL.scheme == "https",
              let host = update.downloadURL.host?.lowercased(),
              host == "kevintobler.ch" || host.hasSuffix(".kevintobler.ch"),
              update.downloadURL.user == nil, update.downloadURL.password == nil,
              update.downloadURL.port == nil || update.downloadURL.port == 443 else {
            throw UpdateError.invalidFeed
        }
        return update
    }

    func isNewer(than version: String, build installedBuild: String) -> Bool {
        let remote = self.version.split(separator: ".")
        let local = version.split(separator: ".")
        for index in 0..<max(remote.count, local.count) {
            let lhs = index < remote.count ? String(remote[index]) : "0"
            let rhs = index < local.count ? String(local[index]) : "0"
            let comparison = lhs.compare(rhs, options: .numeric)
            if comparison != .orderedSame { return comparison == .orderedDescending }
        }
        return build > (Int(installedBuild) ?? 0)
    }
}

enum UpdateError: LocalizedError {
    case invalidFeed
    var errorDescription: String? { "The update server returned invalid update information." }
}

@MainActor
final class AppUpdateController: ObservableObject {
    static let shared = AppUpdateController()
    static let feedURL = URL(string: "https://kevintobler.ch/files/updates/macfossils.json")!
    @Published private(set) var checking = false
    @Published private(set) var available: AppUpdate?
    @Published var automaticChecks: Bool {
        didSet {
            UserDefaults.standard.set(automaticChecks, forKey: "AppUpdateAutomaticChecks")
            if automaticChecks { checkIfDue() }
        }
    }
    private var timer: Timer?
    private var notifyWhenFinished = false

    private init() {
        automaticChecks = UserDefaults.standard.bool(forKey: "AppUpdateAutomaticChecks")
    }

    func start() {
        guard timer == nil else { return }
        checkIfDue()
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkIfDue() }
        }
    }

    private func checkIfDue() {
        let last = UserDefaults.standard.object(forKey: "AppUpdateLastAttempt") as? Date ?? .distantPast
        if automaticChecks && Date().timeIntervalSince(last) >= 86400 { check(manual: false) }
    }

    func check(manual: Bool = true) {
        if checking {
            notifyWhenFinished = notifyWhenFinished || manual
            return
        }
        notifyWhenFinished = manual
        checking = true
        UserDefaults.standard.set(Date(), forKey: "AppUpdateLastAttempt")
        Task {
            defer { checking = false }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 15
            configuration.timeoutIntervalForResource = 25
            configuration.httpShouldSetCookies = false
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            do {
                var request = URLRequest(url: Self.feedURL, cachePolicy: .reloadIgnoringLocalCacheData)
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      let finalURL = http.url, finalURL.scheme == "https", finalURL.path == Self.feedURL.path,
                      finalURL.host?.lowercased() == Self.feedURL.host?.lowercased(),
                      finalURL.port == nil || finalURL.port == 443,
                      http.expectedContentLength <= 1_048_576 else {
                    throw UpdateError.invalidFeed
                }
                var data = Data()
                for try await byte in bytes {
                    guard data.count < 1_048_576 else { throw UpdateError.invalidFeed }
                    data.append(byte)
                }
                let update = try AppUpdate.decode(data)
                let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
                let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
                if update.isNewer(than: version, build: build) {
                    available = update
                    let identity = update.version + ":" + String(update.build)
                    if notifyWhenFinished || UserDefaults.standard.string(forKey: "AppUpdateLastNotified") != identity {
                        UserDefaults.standard.set(identity, forKey: "AppUpdateLastNotified")
                        let alert = NSAlert()
                        alert.messageText = "MacFossils update available"
                        alert.informativeText = "Version \(update.version) (Build \(update.build)) is available. Open the download in your browser and install it manually."
                        alert.addButton(withTitle: "Download")
                        alert.addButton(withTitle: "Later")
                        present(alert) { response in
                            if response == .alertFirstButtonReturn { NSWorkspace.shared.open(update.downloadURL) }
                        }
                    }
                } else {
                    available = nil
                    if notifyWhenFinished {
                        showMessage("MacFossils is up to date", text: "Installed version: \(version) (Build \(build)).")
                    }
                }
            } catch {
                if notifyWhenFinished { showMessage("Update check failed", text: error.localizedDescription) }
            }
        }
    }

    func openAvailableDownload() {
        if let available { NSWorkspace.shared.open(available.downloadURL) }
    }

    private func showMessage(_ title: String, text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        present(alert) { _ in }
    }

    private func present(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        alert.icon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        if let window = NSApp.keyWindow, window.attachedSheet == nil {
            alert.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(alert.runModal())
        }
    }
}
