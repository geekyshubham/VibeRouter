import Foundation

/// The limits as the server read them, so an account is not asked for by two computers.
actor ServerUsage {
    static let shared = ServerUsage()

    struct Report: Decodable {
        struct Account: Decodable {
            let name: String
            let provider: String
            let state: String
            let message: String?
            let checkedAt: Date?
            let plan: Plan?
            let windows: [Window]?
            let groups: [Group]?
            let savedResets: Resets?
        }
        struct Plan: Decodable { let type: String?; let label: String? }
        struct Window: Decodable {
            let label: String
            let unit: String
            let usedPercent: Double
            let used: Double?
            let total: Double?
            let periodMinutes: Int?
            let resetsAt: Date?
            let note: String?
        }
        struct Group: Decodable { let id: String; let title: String; let subtitle: String?; let message: String?; let windows: [Window]? }
        struct Resets: Decodable { let available: Int; let usableNow: Bool; let nextExpiresAt: Date? }

        let checking: Bool
        let accounts: [Account]

        static func decode(_ data: Data) throws -> Report {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(Report.self, from: data)
        }
    }

    private var latest: (report: Report, at: Date, address: URL)?
    private var reading: Task<Report?, Never>?
    /// One update asks for every account, a moment apart.
    private static let isRecent: TimeInterval = 10
    /// Older numbers are read again first. The server decides itself how often a provider may be asked.
    private static let isOld: TimeInterval = 150

    /// Nil when this Mac has to read the limits itself.
    func snapshot(_ type: ServiceType, _ account: AuthAccount) async -> ProviderUsageSnapshot? {
        guard let connection = RemoteServer.shared.route, let report = await report(from: connection) else { return nil }
        let name = AccountSync.State.load().accounts[account.id]?.remoteName ?? account.id
        guard let found = report.accounts.first(where: { $0.name == name }) else { return nil }
        return Self.snapshot(found, for: account, type: type)
    }

    private func report(from connection: ServerConnection) async -> Report? {
        if let latest, latest.address == connection.address, Date().timeIntervalSince(latest.at) < Self.isRecent { return latest.report }
        if let reading { return await reading.value }
        let task = Task { await Self.read(ServerAPI(connection: connection)) }
        reading = task
        let report = await task.value
        reading = nil
        if let report { latest = (report, Date(), connection.address) }
        return report
    }

    private static func read(_ api: ServerAPI) async -> Report? {
        do {
            var report = try Report.decode(await api.call("GET", "quota"))
            let oldest = report.accounts.filter { ["ok", "stale", "error"].contains($0.state) }.compactMap(\.checkedAt).min()
            guard let oldest, Date().timeIntervalSince(oldest) > isOld else { return report }
            try await api.call("POST", "quota/refresh")
            for _ in 0..<8 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                report = try Report.decode(await api.call("GET", "quota"))
                if !report.checking { break }
            }
            return report
        } catch {
            NSLog("[Server] Could not read the limits: %@", error.localizedDescription)
            if case ServerAPI.Failure.refused = error {} else { RemoteServer.shared.requestFailed() }
            return nil
        }
    }

    static func snapshot(_ found: Report.Account, for account: AuthAccount, type: ServiceType, now: Date = Date()) -> ProviderUsageSnapshot? {
        let windows = (found.windows ?? []).map(window)
        let groups = (found.groups ?? []).map {
            ProviderUsageSubAccount(id: $0.id, title: $0.title, subtitle: $0.subtitle.flatMap(text), planType: nil,
                                    windows: ($0.windows ?? []).map(window), errorMessage: $0.message.flatMap(text))
        }
        let hasLimits = !windows.isEmpty || groups.contains { !$0.windows.isEmpty }
        let message = found.message.flatMap(text)
        var error: String?
        switch found.state {
        case "ok", "no_limits":
            break
        case "checking" where hasLimits:
            break
        case "stale", "error":
            error = message ?? "The server could not read the limits."
        case "needs_sign_in":
            // The sign-in here may still work, and reaches the server with the next sync.
            guard account.isExpired else { return nil }
            error = message ?? "This sign-in has ended. Sign in again."
        default: // not checked yet, turned off there, or a provider the server cannot ask
            return nil
        }
        return ProviderUsageSnapshot(
            id: account.id, providerID: type.usageProviderID ?? type.rawValue, source: "VibeRouter server",
            windows: windows, subAccounts: groups, accountEmail: account.email ?? account.login,
            planType: found.plan?.type.flatMap(text), planLabel: found.plan?.label.flatMap(text),
            rateLimitResets: found.savedResets.flatMap { resets in
                resets.available > 0 ? RateLimitResetBank(availableCount: resets.available, nextExpiresAt: resets.nextExpiresAt,
                                                          canRedeem: resets.usableNow, surfaceOnly: !resets.usableNow) : nil
            },
            updatedAt: found.checkedAt, errorMessage: error, isRefreshing: false, isStale: error != nil && hasLimits
        )
    }

    private static func text(_ value: String) -> String? { value.isEmpty ? nil : value }

    private static func window(_ window: Report.Window) -> RateWindow {
        let hasAmounts = window.unit != "percent" && window.total != nil
        return RateWindow(
            usedPercent: window.usedPercent, windowMinutes: window.periodMinutes, resetsAt: window.resetsAt,
            resetDescription: window.note.flatMap(text), label: window.label,
            remainingValue: hasAmounts ? max(0, window.total! - (window.used ?? 0)) : nil, totalValue: hasAmounts ? window.total : nil,
            unitLabel: hasAmounts ? window.unit : nil, displayStyle: hasAmounts ? .creditsRemaining : .percent
        )
    }
}
