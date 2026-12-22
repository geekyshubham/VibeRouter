import Foundation

/// `TokenRefreshService` still reads `retryDelay` through the old name.
typealias ClaudeUsagePoller = UsagePoller

/// Runs every provider's limits check: at most one at a time per account, none while the provider
/// has asked for fewer, and the last good limits when a check fails. Quota checks share a budget
/// with the provider's own clients, so auth-file events and manual refreshes must not turn a
/// throttled endpoint into a retry loop.
actor UsagePoller {
    static let shared = UsagePoller(cacheFile: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/VibeRouter/last-usage.json"))
    static let minimumInterval: TimeInterval = 5 * 60

    /// Claude's endpoint is the only one with a budget small enough to need a floor between checks.
    static func interval(for providerID: String) -> TimeInterval {
        providerID == "claude" ? minimumInterval : 0
    }

    struct Response {
        let snapshot: ProviderUsageSnapshot
        var rateLimited = false
        var retryAfter: String? = nil
    }

    private var pending: [String: Task<ProviderUsageSnapshot, Never>] = [:]
    private var snapshots: [String: ProviderUsageSnapshot] = [:]
    private var deadlines: [String: Date] = [:]
    private var failures: [String: Int] = [:]
    private let cacheFile: URL?
    private var lastSuccessful: [String: SavedQuota]

    // Store quota values only; OAuth credentials never enter this cache.
    private struct SavedQuota: Codable {
        let windows: [RateWindow]
        let updatedAt: Date
        var planType: String? = nil
        var planLabel: String? = nil
        var source: String? = nil
        var subAccounts: [ProviderUsageSubAccount]? = nil
        var rateLimitResets: RateLimitResetBank? = nil
    }

    init(cacheFile: URL? = nil) {
        self.cacheFile = cacheFile
        self.lastSuccessful = cacheFile.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([String: SavedQuota].self, from: $0) } ?? [:]
    }

    /// `key` starts with the account ID and names the login behind it, so changing the account
    /// behind a file cannot reuse its limits.
    func fetch(
        key: String,
        interval: TimeInterval = minimumInterval,
        now: Date = Date(),
        operation: @escaping @Sendable () async -> Response
    ) async -> ProviderUsageSnapshot {
        if let snapshot = snapshots[key], let deadline = deadlines[key], now < deadline {
            return snapshot
        }
        if let task = pending[key] { return await task.value }
        let task = Task {
            let signal = SlowDownSignal()
            var response = await UsageHTTP.$signal.withValue(signal) { await operation() }
            if let asked = signal.asked {
                response.rateLimited = true
                response.retryAfter = response.retryAfter ?? asked.retryAfter
            }
            return self.record(response, key: key, interval: interval, now: now)
        }
        pending[key] = task
        return await task.value
    }

    /// Drops accounts that were removed, or whose file now holds another login.
    func forgetAccounts(except accountIDs: Set<String>) {
        let gone = lastSuccessful.keys.filter { key in !accountIDs.contains { key.hasPrefix($0 + ":") } }
        for key in gone {
            lastSuccessful[key] = nil
            snapshots[key] = nil
            deadlines[key] = nil
            failures[key] = nil
        }
        if !gone.isEmpty { save() }
    }

    /// After the user spends a saved reset, the next check must not wait for the interval.
    func expire(accountID: String) {
        for key in deadlines.keys where key.hasPrefix(accountID + ":") && failures[key] == nil { deadlines[key] = nil }
    }

    private func record(_ response: Response, key: String, interval: TimeInterval, now: Date) -> ProviderUsageSnapshot {
        pending[key] = nil
        var snapshot = response.snapshot
        var deadline = now.addingTimeInterval(interval)
        var slowDownNotice: String?
        if response.rateLimited {
            let count = min((failures[key] ?? 0) + 1, 5)
            failures[key] = count
            let backoff = Self.minimumInterval * pow(2, Double(count - 1))
            deadline = now.addingTimeInterval(max(backoff, Self.retryDelay(response.retryAfter, now: now)))
            let provider = UsageProviderNaming.displayName(forProviderID: snapshot.providerID)
            slowDownNotice = "\(provider) asked VibeRouter to check less often. Next check after \(ResetCountdownFormatter.absoluteTime(deadline))."
        } else {
            failures[key] = nil
        }

        if snapshot.hasLimits, let updatedAt = snapshot.updatedAt {
            // Only a side request was refused when the limits themselves arrived.
            lastSuccessful[key] = SavedQuota(
                windows: snapshot.windows, updatedAt: updatedAt,
                planType: snapshot.planType, planLabel: snapshot.planLabel, source: snapshot.source,
                subAccounts: snapshot.subAccounts, rateLimitResets: snapshot.rateLimitResets
            )
            save()
        } else if let error = slowDownNotice ?? snapshot.errorMessage {
            // A refused login must allow a retry with newly adopted credentials.
            if slowDownNotice == nil { deadline = now }
            let previous = lastSuccessful[key]
            snapshot = ProviderUsageSnapshot(
                id: snapshot.id, providerID: snapshot.providerID,
                source: previous?.source ?? snapshot.source,
                windows: previous?.windows ?? [],
                subAccounts: previous?.subAccounts ?? snapshot.subAccounts,
                accountEmail: snapshot.accountEmail,
                planType: previous?.planType ?? snapshot.planType,
                planLabel: previous?.planLabel ?? snapshot.planLabel,
                rateLimitResets: previous?.rateLimitResets,
                updatedAt: previous?.updatedAt,
                errorMessage: error,
                isStale: previous != nil
            )
        }
        deadlines[key] = deadline
        snapshots[key] = snapshot
        return snapshot
    }

    private func save() {
        guard let cacheFile else { return }
        do {
            try FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(lastSuccessful).write(to: cacheFile, options: .atomic)
        } catch {
            NSLog("[UsagePoller] Could not save last known limits: %@", error.localizedDescription)
        }
    }

    static func retryDelay(_ header: String?, now: Date) -> TimeInterval {
        guard let header else { return 0 }
        if let seconds = TimeInterval(header.trimmingCharacters(in: .whitespacesAndNewlines)), seconds.isFinite {
            return max(0, seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return max(0, formatter.date(from: header)?.timeIntervalSince(now) ?? 0)
    }
}

/// Set when any request of one check is told to slow down.
final class SlowDownSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var value: (host: String, retryAfter: String?)?

    var asked: (host: String, retryAfter: String?)? {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func record(host: String, retryAfter: String?) {
        lock.lock(); defer { lock.unlock() }
        value = value ?? (host, retryAfter)
    }
}

/// The requests of a limits check. The provider's "slow down" reaches the poller from every one of
/// them, side requests included, and the rest of the check stops asking that host.
enum UsageHTTP {
    @TaskLocal static var signal: SlowDownSignal?

    struct SlowedDown: LocalizedError {
        var errorDescription: String? { "The provider asked VibeRouter to check less often." }
    }

    static func data(for request: URLRequest, session: URLSession = AppHTTP.session) async throws -> (Data, URLResponse) {
        let host = request.url?.host ?? ""
        if signal?.asked?.host == host { throw SlowedDown() }
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, asksToSlowDown(http) {
            signal?.record(host: host, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        }
        return (data, response)
    }

    static func asksToSlowDown(_ response: HTTPURLResponse) -> Bool {
        response.statusCode == 429
            || (response.statusCode == 503 && response.value(forHTTPHeaderField: "Retry-After") != nil)
    }
}

/// Values that change rarely and cost requests against the same budget: saved resets, plan names.
actor HourlyUsageDetails {
    static let shared = HourlyUsageDetails()
    static let lifetime: TimeInterval = 60 * 60
    private static let retryInterval: TimeInterval = 10 * 60

    private var entries: [String: (value: Any?, expiresAt: Date)] = [:]

    /// A failed read keeps the previous value and is tried again sooner.
    func value<T: Sendable>(_ key: String, now: Date = Date(), fetch: @Sendable () async -> T?) async -> T? {
        if let entry = entries[key], now < entry.expiresAt { return entry.value as? T }
        let fresh = await fetch()
        let value = fresh ?? entries[key]?.value as? T
        entries[key] = (value, now.addingTimeInterval(fresh == nil ? Self.retryInterval : Self.lifetime))
        return value
    }

    /// After a reset is spent the saved count is wrong.
    func removeAll() { entries = [:] }
}
