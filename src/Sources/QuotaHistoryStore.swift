import Foundation

/// Pooled quota per provider over time, so the Quota pools chart can draw what
/// was recorded and how fast it drains. Stores percentages only, never tokens
/// or credentials.
@MainActor
final class QuotaHistoryStore: ObservableObject {
    static let shared = QuotaHistoryStore(file: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/VibeRouter/quota-history.json"))

    /// One sample per provider per interval; a newer reading inside it replaces the last.
    static let sampleInterval: TimeInterval = 5 * 60
    static let retention: TimeInterval = 14 * 86_400
    /// Older than a day, the chart cannot show more than this and the burn does not look back that far.
    static let oldSampleInterval: TimeInterval = 30 * 60

    @Published private(set) var samples: [String: [QuotaPoolSample]]
    private let file: URL?

    init(file: URL? = nil) {
        self.file = file
        samples = file.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([String: [QuotaPoolSample]].self, from: $0) } ?? [:]
    }

    nonisolated static func poolAccount(for snapshot: ProviderUsageSnapshot, at now: Date = Date()) -> QuotaPoolAccount? {
        guard snapshot.hasIndependentQuotaPools, !snapshot.subAccounts.isEmpty else {
            return poolAccount(of: snapshot.windows + snapshot.subAccounts.flatMap(\.windows), at: now)
        }
        // Google's own pool stands for the account, as in its headline; the others are separate.
        let groups = snapshot.subAccounts.map(\.windows)
        if let google = groups.first(where: { $0.contains { $0.isGooglePool } }) {
            return poolAccount(of: google, at: now)
        }
        return groups.compactMap { poolAccount(of: $0, at: now) }.max { $0.remaining < $1.remaining }
    }

    /// The longest window, and the emptier of two equally long ones, with the shorter ones on top.
    private nonisolated static func poolAccount(of all: [RateWindow], at now: Date) -> QuotaPoolAccount? {
        let windows = all.filter { !$0.isOptional }
        func remaining(_ window: RateWindow) -> Double { max(0, min(100, 100 - window.usedPercent(at: now))) }
        guard let longest = windows.max(by: { a, b in
            let la = a.windowMinutes ?? 0, lb = b.windowMinutes ?? 0
            return la != lb ? la < lb : remaining(a) > remaining(b)
        }) else { return nil }
        let shorter = windows.filter { window in
            guard let minutes = window.windowMinutes, minutes > 0, !window.hasReset(at: now) else { return false }
            return minutes < longest.windowMinutes ?? 0
        }
        return QuotaPoolAccount(
            remaining: remaining(longest),
            resetsAt: longest.resetsAt,
            periodMinutes: longest.windowMinutes ?? 10_080,
            shorterLimits: shorter.map { .init(remaining: remaining($0), resetsAt: $0.resetsAt) }
        )
    }

    /// Every account whose limits are known, per provider. A running or failed check keeps the last
    /// good limits, so its account stays too: dropping it made the pool shrink on every refresh.
    nonisolated static func pools(from snapshots: [ProviderUsageSnapshot], at now: Date = Date()) -> [String: [QuotaPoolAccount]] {
        var pools: [String: [QuotaPoolAccount]] = [:]
        for snapshot in snapshots {
            guard let account = poolAccount(for: snapshot, at: now) else { continue }
            pools[snapshot.providerID, default: []].append(account)
        }
        return pools
    }

    func record(_ snapshots: [ProviderUsageSnapshot], now: Date = Date()) {
        // A provider that could not be read at all has nothing new to record.
        let read = Set(snapshots.filter { !$0.isStale }.map(\.providerID))
        let pools = Self.pools(from: snapshots, at: now).filter { read.contains($0.key) }
        guard !pools.isEmpty else { return }
        var updated = samples
        for (providerID, accounts) in pools {
            let usable = accounts.reduce(0) { $0 + $1.remaining }
            let longest = accounts.reduce(0) { $0 + $1.longestRemaining }
            let sample = QuotaPoolSample(
                at: now,
                remaining: usable,
                capacity: Double(accounts.count * 100),
                longestRemaining: longest == usable ? nil : longest
            )
            var series = Self.thinned(updated[providerID] ?? [], now: now)
            // Measured from the sample before: replacing the last one on every refresh would move
            // it along for good and never add another.
            if series.count > 1, let last = series.last, last.capacity == sample.capacity,
               now.timeIntervalSince(series[series.count - 2].at) < Self.sampleInterval {
                series[series.count - 1] = sample
            } else {
                series.append(sample)
            }
            updated[providerID] = series
        }
        guard updated != samples else { return }
        samples = updated
        save()
    }

    private static func thinned(_ series: [QuotaPoolSample], now: Date) -> [QuotaPoolSample] {
        var lastBucket: Int?
        return series.filter { sample in
            let age = now.timeIntervalSince(sample.at)
            guard age < retention else { return false }
            guard age > 86_400 else { return true }
            let bucket = Int(sample.at.timeIntervalSince1970 / oldSampleInterval)
            defer { lastBucket = bucket }
            return bucket != lastBucket
        }
    }

    private func save() {
        guard let file else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(samples).write(to: file, options: .atomic)
        } catch {
            NSLog("[QuotaHistory] Could not save quota history: %@", error.localizedDescription)
        }
    }
}
