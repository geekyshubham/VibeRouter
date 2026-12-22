import Foundation

/// When a limit runs out at the current pace, from the readings of the last hours. Holds
/// percentages and reset dates only.
final class UsageForecast: @unchecked Sendable {
    static let shared = UsageForecast(file: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/VibeRouter/usage-pace.json"))

    struct Reading: Codable, Equatable {
        let at: Date
        let used: Double
        let resetsAt: Date?
    }

    /// Two workspaces under one login can have limits of the same name, so each keeps its own series.
    private struct Series: Codable, Equatable {
        let limit: String
        let workspace: String?
        var readings: [Reading]
    }

    private let lock = NSLock()
    private let file: URL?
    private var series: [String: [Series]]

    init(file: URL? = nil) {
        self.file = file
        series = file.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([String: [Series]].self, from: $0) } ?? [:]
    }

    /// Nil without enough recent readings, when the limit is already used up, when it is not being
    /// used, and when it resets before it would run out.
    static func runsOutAt(accountID: String, window: RateWindow, now: Date = Date()) -> Date? {
        shared.runsOutAt(accountID: accountID, window: window, now: now)
    }

    func runsOutAt(accountID: String, window: RateWindow, now: Date = Date()) -> Date? {
        guard !window.isUnreadable, !window.hasReset(at: now), window.usedPercent < 100 else { return nil }
        let limit = Self.limitName(window)
        lock.lock()
        let matching = (series[accountID] ?? []).filter { $0.limit == limit }
        lock.unlock()
        let readings = matching.count == 1 ? matching[0].readings : matching.first {
            $0.readings.last?.used == window.usedPercent && $0.readings.last?.resetsAt == window.resetsAt
        }?.readings
        guard let readings, let last = readings.last,
              let perSecond = Self.pace(readings, lookback: Self.lookback(window), now: now), perSecond > 0
        else { return nil }
        let runsOut = max(now, last.at.addingTimeInterval((100 - window.usedPercent) / perSecond))
        if let resetsAt = window.resetsAt, runsOut >= resetsAt { return nil }
        return runsOut
    }

    /// Percent per second. A reset in between is not negative use: what the new period shows was
    /// used after it.
    static func pace(_ readings: [Reading], lookback: TimeInterval, now: Date) -> Double? {
        let start = now.addingTimeInterval(-lookback)
        let recent = readings.filter { $0.at >= start && $0.at <= now }
        guard let first = recent.first, let last = recent.last else { return nil }
        let span = last.at.timeIntervalSince(first.at)
        guard span >= lookback / 4 else { return nil }
        let used = zip(recent, recent.dropFirst()).reduce(0.0) { total, pair in
            let (a, b) = pair
            let hasReset = a.resetsAt.map { $0 <= b.at } ?? false
            return total + (hasReset ? b.used : max(0, b.used - a.used))
        }
        return used / span
    }

    /// An hour says how fast a 5-hour limit goes. A weekly one needs a whole day, nights included.
    static func lookback(_ window: RateWindow) -> TimeInterval {
        (window.windowMinutes ?? 10_080) <= 360 ? 3600 : 86_400
    }

    func record(_ snapshots: [ProviderUsageSnapshot], now: Date = Date()) {
        lock.lock()
        let before = series
        for snapshot in snapshots where !snapshot.isStale {
            let at = snapshot.updatedAt ?? now
            let groups = [(nil, snapshot.windows)] + snapshot.subAccounts.map { (Optional($0.id), $0.windows) }
            for (workspace, windows) in groups {
                for window in windows where !window.isUnreadable && !window.isOptional {
                    append(Reading(at: at, used: window.usedPercent, resetsAt: window.resetsAt),
                           to: Self.limitName(window), workspace: workspace, accountID: snapshot.id,
                           spacing: Self.lookback(window) / 12)
                }
            }
        }
        // A removed account goes with its last reading.
        for (accountID, all) in series {
            let kept = all.compactMap { one -> Series? in
                var one = one
                one.readings.removeAll { now.timeIntervalSince($0.at) > 86_400 }
                return one.readings.isEmpty ? nil : one
            }
            series[accountID] = kept.isEmpty ? nil : kept
        }
        let after = series
        lock.unlock()
        if after != before { save(after) }
    }

    /// The last reading is always the newest one; the ones before it stay `spacing` apart.
    private func append(_ reading: Reading, to limit: String, workspace: String?, accountID: String, spacing: TimeInterval) {
        var all = series[accountID] ?? []
        let index = all.firstIndex { $0.limit == limit && $0.workspace == workspace } ?? all.endIndex
        if index == all.endIndex { all.append(Series(limit: limit, workspace: workspace, readings: [])) }
        var readings = all[index].readings
        if let last = readings.last, reading.at <= last.at { return }
        if readings.count > 1, let last = readings.last,
           reading.at.timeIntervalSince(readings[readings.count - 2].at) < spacing,
           reading.used >= last.used {
            readings.removeLast()
        }
        readings.append(reading)
        all[index].readings = readings
        series[accountID] = all
    }

    private static func limitName(_ window: RateWindow) -> String {
        "\(window.label ?? "")|\(window.windowMinutes ?? 0)"
    }

    private func save(_ series: [String: [Series]]) {
        guard let file else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(series).write(to: file, options: .atomic)
            // Account names are in here.
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            NSLog("[UsageForecast] Could not save the recent readings: %@", error.localizedDescription)
        }
    }
}
