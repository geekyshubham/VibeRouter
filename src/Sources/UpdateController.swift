import AppKit
import Sparkle
import SwiftUI

/// Finds newer versions. A build made with an update feed and signing key installs them itself
/// through Sparkle. Any other build, such as one made from source, looks at the public GitHub
/// releases once a day and links to the download page.
@MainActor
final class UpdateController: NSObject, ObservableObject {
    static let shared = UpdateController()
    nonisolated static let releasesPage = URL(string: "https://github.com/Geekyshubham/VibeRouter/releases")!
    private static let latestRelease = URL(string: "https://api.github.com/repos/Geekyshubham/VibeRouter/releases/latest")!
    private static let day: TimeInterval = 24 * 3600

    enum Status: Equatable { case idle, checking, upToDate, failed }

    /// The newer version, or nil when there is none that we know of.
    @Published var available: String?
    @Published private(set) var status = Status.idle

    let currentVersion: String
    private let defaults: UserDefaults
    private var sparkle: SPUStandardUpdaterController?
    private var timer: Timer?
    private var downloadPage = releasesPage

    var canSelfUpdate: Bool { sparkle != nil }

    init(bundleInfo: [String: Any] = Bundle.main.infoDictionary ?? [:], defaults: UserDefaults = .standard) {
        currentVersion = bundleInfo["CFBundleShortVersionString"] as? String ?? ""
        self.defaults = defaults
        super.init()
        if Self.hasFeed(bundleInfo) {
            sparkle = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        }
    }

    /// Sparkle must never run without a key, because it would then accept unsigned updates.
    nonisolated static func hasFeed(_ info: [String: Any]) -> Bool {
        let feed = info["SUFeedURL"] as? String ?? "", key = info["SUPublicEDKey"] as? String ?? ""
        return feed.hasPrefix("https://") && !key.isEmpty
    }

    /// Starts the daily check. Call once at launch.
    func start() {
        if let sparkle {
            sparkle.startUpdater()
            return
        }
        guard timer == nil, !currentVersion.isEmpty else { return }
        checkIfDue()
        // Hourly, so a Mac that slept through the due time catches up soon after it wakes.
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkIfDue() }
        }
    }

    var checksAutomatically: Bool {
        get { sparkle?.updater.automaticallyChecksForUpdates ?? (defaults.object(forKey: "updates.automatic") as? Bool ?? true) }
        set {
            objectWillChange.send()
            if let sparkle { sparkle.updater.automaticallyChecksForUpdates = newValue }
            else { defaults.set(newValue, forKey: "updates.automatic") }
        }
    }

    func checkForUpdates() {
        if let sparkle {
            NSApp.activate(ignoringOtherApps: true)
            sparkle.checkForUpdates(nil)
        } else {
            Task { await checkGitHub() }
        }
    }

    /// Installs through Sparkle when possible, otherwise opens the download page.
    func getUpdate() {
        if canSelfUpdate { checkForUpdates() } else { NSWorkspace.shared.open(downloadPage) }
    }

    private func checkIfDue() {
        let last = defaults.object(forKey: "updates.lastCheck") as? Date ?? .distantPast
        guard checksAutomatically, abs(last.timeIntervalSinceNow) >= Self.day else { return }
        Task { await checkGitHub() }
    }

    func checkGitHub(fetch: (URLRequest) async throws -> (Data, URLResponse) = { try await AppHTTP.session.data(for: $0) }) async {
        guard status != .checking else { return }
        status = .checking
        var request = URLRequest(url: Self.latestRelease, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("VibeRouter", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await fetch(request), (response as? HTTPURLResponse)?.statusCode == 200,
              let release = Self.release(from: data) else {
            status = .failed
            return
        }
        defaults.set(Date(), forKey: "updates.lastCheck")
        downloadPage = release.page
        available = Self.isVersion(release.version, newerThan: currentVersion) ? release.version : nil
        status = .upToDate
    }

    nonisolated static func release(from data: Data) -> (version: String, page: URL)? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String, tag.contains(where: \.isNumber) else { return nil }
        let page = (json["html_url"] as? String).flatMap(URL.init).flatMap { $0.scheme == "https" && $0.host == "github.com" ? $0 : nil }
        return (tag.hasPrefix("v") ? String(tag.dropFirst()) : tag, page ?? releasesPage)
    }

    /// 1.10.0 is newer than 1.9.0, and 1.5.0 is newer than its own pre-release 1.5.0-rc.1.
    nonisolated static func isVersion(_ lhs: String, newerThan rhs: String) -> Bool {
        func parts(_ version: String) -> (numbers: [Int], preRelease: String?) {
            let pieces = version.split(separator: "-", maxSplits: 1).map(String.init)
            let numbers = (pieces.first ?? "").split(separator: ".").map { Int($0) ?? 0 }
            return (numbers + Array(repeating: 0, count: max(0, 3 - numbers.count)), pieces.count > 1 ? pieces[1] : nil)
        }
        let a = parts(lhs), b = parts(rhs)
        if a.numbers != b.numbers { return b.numbers.lexicographicallyPrecedes(a.numbers) }
        switch (a.preRelease, b.preRelease) {
        case (nil, .some): return true
        case (let a?, let b?): return a.compare(b, options: .numeric) == .orderedDescending
        default: return false
        }
    }
}

extension UpdateController: SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let version = item.displayVersionString
        Task { @MainActor in available = version; status = .upToDate }
    }

    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        Task { @MainActor in available = nil; status = .upToDate }
    }

    /// A menu bar app has no window in front, so Sparkle's alert would open behind other apps.
    /// An update found in the background shows in the app instead, until the user asks for it.
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool { immediateFocus }
}

struct UpdateRow: View {
    @ObservedObject private var updates = UpdateController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(DS.Font.body)
                    Text(detail).font(DS.Font.label).foregroundStyle(Palette.textSecondary)
                }
                Spacer()
                if updates.available != nil {
                    Button(updates.canSelfUpdate ? "Install Update…" : "Open Download Page") { updates.getUpdate() }
                } else {
                    Button("Check for Updates") { updates.checkForUpdates() }
                        .disabled(updates.status == .checking)
                }
            }
            Toggle("Check once a day", isOn: Binding(get: { updates.checksAutomatically }, set: { updates.checksAutomatically = $0 }))
        }
    }

    private var title: String {
        updates.available.map { "VibeRouter \($0) is available" } ?? "VibeRouter \(updates.currentVersion)"
    }

    private var detail: String {
        if updates.available != nil { return "You have version \(updates.currentVersion)." }
        switch updates.status {
        case .idle: return "Not checked since VibeRouter opened."
        case .checking: return "Checking…"
        case .upToDate: return "This is the newest version."
        case .failed: return "Could not reach GitHub. Check your connection and try again."
        }
    }
}
