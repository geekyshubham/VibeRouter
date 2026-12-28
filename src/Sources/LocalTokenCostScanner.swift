import Foundation

// `UsageVolumeUnit` lives in UsageVolumeUnit.swift.

struct ModelTokenUsage: Equatable, Identifiable {
    var id: String { model }
    let model: String
    /// Uncached input only; cache reads and writes are reported separately.
    let inputTokens: Int
    let outputTokens: Int
    let cacheReadTokens: Int
    let cacheWriteTokens: Int
    /// Volume in `volumeUnit` (tokens, millicredits, or estimated tokens).
    let totalTokens: Int
    let estimatedCostUSD: Double
    let requestCount: Int
    let volumeUnit: UsageVolumeUnit
    /// How an estimated row was derived (e.g. "context meter"), shown instead of a generic caption.
    let estimateBasis: String?

    init(
        model: String,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int,
        cacheWriteTokens: Int = 0,
        totalTokens: Int,
        estimatedCostUSD: Double,
        requestCount: Int,
        volumeUnit: UsageVolumeUnit = .tokens,
        estimateBasis: String? = nil
    ) {
        self.model = model
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.totalTokens = totalTokens
        self.estimatedCostUSD = estimatedCostUSD
        self.requestCount = requestCount
        self.volumeUnit = volumeUnit
        self.estimateBasis = estimateBasis
    }

    func adding(_ other: ModelTokenUsage) -> ModelTokenUsage {
        ModelTokenUsage(
            model: model,
            inputTokens: inputTokens + other.inputTokens,
            outputTokens: outputTokens + other.outputTokens,
            cacheReadTokens: cacheReadTokens + other.cacheReadTokens,
            cacheWriteTokens: cacheWriteTokens + other.cacheWriteTokens,
            totalTokens: totalTokens + other.totalTokens,
            estimatedCostUSD: estimatedCostUSD + other.estimatedCostUSD,
            requestCount: requestCount + other.requestCount,
            volumeUnit: volumeUnit,
            estimateBasis: estimateBasis
        )
    }
}

extension ProviderCostSnapshot {
    /// Totals of per-day rows that are all in tokens.
    static func make(providerID: String, days: [UsageDayKey: DailyProviderUsage], now: Date) -> ProviderCostSnapshot {
        let today = days[UsageDayKey(date: now)]
        var models: [String: ModelTokenUsage] = [:]
        for day in days.keys.sorted() {
            for row in days[day]?.models ?? [] {
                let usage = ModelTokenUsage(
                    model: row.model,
                    inputTokens: row.inputTokens,
                    outputTokens: row.outputTokens,
                    cacheReadTokens: row.cacheReadTokens,
                    cacheWriteTokens: row.cacheWriteTokens,
                    totalTokens: row.totalVolume,
                    estimatedCostUSD: row.estimatedCostUSD,
                    requestCount: row.requestCount
                )
                models[row.model] = models[row.model]?.adding(usage) ?? usage
            }
        }
        let rows = models.values.sorted { $0.totalTokens != $1.totalTokens ? $0.totalTokens > $1.totalTokens : $0.model < $1.model }
        return make(
            providerID: providerID,
            sessionTokens: today?.totalVolume ?? 0,
            sessionCostUSD: today?.totalCostUSD ?? 0,
            last30DaysTokens: rows.reduce(0) { $0 + $1.totalTokens },
            last30DaysCostUSD: rows.reduce(0) { $0 + $1.estimatedCostUSD },
            models: rows,
            updatedAt: now
        )
    }

    static func make(
        providerID: String,
        sessionTokens: Int,
        sessionCostUSD: Double?,
        last30DaysTokens: Int,
        last30DaysCostUSD: Double?,
        models: [ModelTokenUsage] = [],
        volumeUnit: UsageVolumeUnit = .tokens,
        updatedAt: Date? = Date(),
        estimatedTokensLowerBound30d: Int? = nil
    ) -> ProviderCostSnapshot {
        ProviderCostSnapshot(
            id: providerID,
            providerID: providerID,
            sessionTokens: sessionTokens,
            sessionCostUSD: sessionCostUSD,
            last30DaysTokens: last30DaysTokens,
            last30DaysCostUSD: last30DaysCostUSD,
            models: models,
            volumeUnit: volumeUnit,
            updatedAt: updatedAt,
            estimatedTokensLowerBound30d: estimatedTokensLowerBound30d
        )
    }
}

/// Scans local CLI session logs (Codex `rollout-*.jsonl`, Claude `projects/**/*.jsonl`, …)
/// to estimate token volume, per-model breakdown, and API-equivalent $ per provider.
///
/// Correctness notes:
/// - Codex: `token_usage_record` lines (one per response, keyed by `response_id`) are the
///   source of truth when a rollout has them; older rollouts fall back to the per-turn
///   `last_token_usage` delta of `token_count` events. Subagent rollouts replay the parent's
///   history below `session_meta.subagent_history_start_ordinal`, and plain forks
///   (`forked_from_id`) open with a replay burst of the parent's turns; both are skipped.
/// - Claude writes ONE line per content block of an assistant turn, each repeating that
///   API request's usage. Requests are deduped by `message.id`|`requestId` — last line wins
///   within a file, the most complete copy (largest output) wins across files.
/// - Requests keep their own prompt size and service tier, so long-context tiers, 1-hour cache
///   writes and fast mode apply per request. They are priced when added up, not when read.
/// - Files are streamed line by line with a substring pre-filter, so no size cap is needed;
///   append-only `.jsonl` files resume from the last parsed byte offset.
/// - Any tool can be pointed at VibeRouter, so a row belongs to the provider that answered
///   (`UsageRouting`), not to the tool that logged it. `kiro/…` models are counted by the Kiro ledger.
enum LocalTokenCostScanner {
    // MARK: - Entry points

    /// Everything the app shows about local usage, from one pass over the logs.
    static func sweep(now: Date = Date(), historyDays: Int = 30) -> (costs: [ProviderCostSnapshot], daily: [ProviderDailyScan]) {
        let trees = scanTrees(now: now, historyDays: historyDays)
        return (costSnapshots(trees, now: now, historyDays: historyDays), dailyScans(trees, now: now, historyDays: historyDays))
    }

    /// Totals per provider, for callers that do not need the per-day rows.
    static func allProviderSnapshots(now: Date = Date(), historyDays: Int = 30) -> [ProviderCostSnapshot] {
        costSnapshots(scanTrees(now: now, historyDays: historyDays), now: now, historyDays: historyDays)
    }

    /// One-off rebuild of whole-history rows (store migrations). Ignores the analytics window.
    static func fullHistoryDailyScans(
        providers: Set<String>,
        now: Date = Date(),
        historyDays: Int = UsageDailyStore.retentionDays
    ) -> [ProviderDailyScan] {
        dailyScans(scanTrees(now: now, historyDays: historyDays), now: now, historyDays: historyDays, only: providers)
    }

    /// Whether a scan could find anything new. Walks folders, so never call it on the main thread.
    static func hasActivity(since date: Date) -> Bool {
        UsageLogRoots.current().hasActivity(since: date)
    }

    private static func scanTrees(now: Date, historyDays: Int) -> TreeScan {
        scanTrees(.current(), routing: .current(), now: now, historyDays: historyDays, cache: .shared)
    }

    /// Each provider is isolated so one bad tree/DB cannot blank the whole Analytics tab.
    private static func costSnapshots(_ trees: TreeScan, now: Date, historyDays: Int) -> [ProviderCostSnapshot] {
        let readers: [() -> ProviderCostSnapshot?] = [
            { LocalKiroCredits.costSnapshot(now: now, historyDays: historyDays, proxyEntries: trees.kiroProxyEntries) },
            { LocalGrokUsage.costSnapshot(now: now, historyDays: historyDays) },
            { LocalCursorUsage.costSnapshot(now: now, historyDays: historyDays) },
            { LocalOpenCodeUsage.costSnapshot(now: now, historyDays: historyDays) },
            { LocalAntigravityUsage.costSnapshot(now: now, historyDays: historyDays) },
            { LocalCopilotUsage.costSnapshot(now: now, historyDays: historyDays) },
        ]
        // autoreleasepool keeps transient JSON/SQLite buffers from accumulating across providers.
        let own = readers.compactMap { read in autoreleasepool { read() } }
        var results = merging(own, with: trees.costSnapshots(now: now))
        if trees.hasCompressedCodexLogs {
            let window = UsageDayKey(date: analyticsCutoffStart(now: now, historyDays: historyDays))...UsageDayKey(date: now)
            let codex = codexSnapshot(trees, remembered: UsageDailyStore.summaries(from: window.lowerBound, to: window.upperBound), now: now)
            results.removeAll { $0.providerID == "codex" }
            results.append(codex)
        }
        NSLog("[UsageScan] snapshots=%d providers=%@", results.count, results.map(\.providerID).joined(separator: ","))
        return results
    }

    /// Per-provider daily scans, each flagged authoritative (with its covered day range) only
    /// when every source was read successfully.
    ///
    /// Covers the same providers as `costSnapshots`, deliberately: a provider omitted here
    /// would make the by-date view under-report the very same day the Overview reports
    /// correctly. Providers whose day attribution is weaker carry an honest
    /// `DailyUsageFidelity` and the UI shows the caveat.
    private static func dailyScans(
        _ trees: TreeScan,
        now: Date,
        historyDays: Int,
        only wanted: Set<String>? = nil
    ) -> [ProviderDailyScan] {
        let readers: [(id: String, read: () -> ProviderDailyScan)] = [
            ("kiro", { kiroDailyScan(now: now, historyDays: historyDays, proxyEntries: trees.kiroProxyEntries) }),
            ("opencode", { providerDailyScan(LocalOpenCodeUsage.dailyUsageScan(now: now, historyDays: historyDays)) }),
            ("antigravity", { providerDailyScan(LocalAntigravityUsage.dailyUsageScan(now: now, historyDays: historyDays)) }),
            ("grok", { providerDailyScan(LocalGrokUsage.dailyUsageScan(now: now, historyDays: historyDays)) }),
            ("copilot", { providerDailyScan(LocalCopilotUsage.dailyUsageScan(now: now, historyDays: historyDays)) }),
            ("cursor", {
                let cursor = LocalCursorUsage.scan(now: now, historyDays: historyDays)
                return providerDailyScan(LocalDailyUsageScan(
                    providerID: "cursor",
                    days: LocalCursorUsage.dailyUsage(from: cursor.entries),
                    cutoffStart: analyticsCutoffStart(now: now, historyDays: historyDays),
                    now: now,
                    isComplete: cursor.complete,
                    sources: cursor.sources,
                    oldestSource: cursor.oldestChatStore
                ))
            }),
        ]
        let own = readers.filter { wanted?.contains($0.id) != false }.map { reader in autoreleasepool { reader.read() } }
        return merging(own, with: trees.dailyScans(now: now).filter { wanted?.contains($0.providerID) != false })
    }

    static let compressedCodexNotice =
        "Codex has compressed some older sessions, which VibeRouter cannot read. Days it had already counted are included."

    /// Fills in days whose rollouts Codex has compressed since from what earlier scans recorded.
    static func codexSnapshot(_ trees: TreeScan, remembered: [DailyUsageSummary], now: Date) -> ProviderCostSnapshot {
        var days = trees.dailyScans(now: now).first { $0.providerID == "codex" }?.days ?? [:]
        for summary in remembered {
            guard let stored = summary.providers.first(where: { $0.providerID == "codex" }),
                  stored.totalVolume > days[summary.day]?.totalVolume ?? 0
            else { continue }
            days[summary.day] = stored
        }
        var snapshot = ProviderCostSnapshot.make(providerID: "codex", days: days, now: now)
        snapshot.notice = compressedCodexNotice
        return snapshot
    }

    // MARK: - Joining a provider's own logs with what other tools logged for it

    static func merging(_ own: [ProviderCostSnapshot], with routed: [ProviderCostSnapshot]) -> [ProviderCostSnapshot] {
        var results = own
        for extra in routed {
            guard let index = results.firstIndex(where: { $0.providerID == extra.providerID }) else {
                results.append(extra)
                continue
            }
            let base = results[index]
            // Exact tokens and a provider's own estimates never share a headline; estimates stay as rows.
            let addsUp = base.volumeUnit == extra.volumeUnit
            var models = base.models
            for row in extra.models {
                if let same = models.firstIndex(where: { $0.model == row.model && $0.volumeUnit == row.volumeUnit }) {
                    models[same] = models[same].adding(row)
                } else {
                    models.append(row)
                }
            }
            results[index] = ProviderCostSnapshot.make(
                providerID: base.providerID,
                sessionTokens: (addsUp ? base.sessionTokens : 0) + extra.sessionTokens,
                sessionCostUSD: (addsUp ? base.sessionCostUSD ?? 0 : 0) + (extra.sessionCostUSD ?? 0),
                last30DaysTokens: (addsUp ? base.last30DaysTokens : 0) + extra.last30DaysTokens,
                last30DaysCostUSD: (addsUp ? base.last30DaysCostUSD ?? 0 : 0) + (extra.last30DaysCostUSD ?? 0),
                models: models.sorted { $0.totalTokens > $1.totalTokens },
                volumeUnit: extra.volumeUnit,
                updatedAt: extra.updatedAt,
                estimatedTokensLowerBound30d: base.estimatedTokensLowerBound30d
            )
        }
        return results
    }

    static func merging(_ own: [ProviderDailyScan], with routed: [ProviderDailyScan]) -> [ProviderDailyScan] {
        var results = own
        for extra in routed {
            guard let index = results.firstIndex(where: { $0.providerID == extra.providerID }) else {
                results.append(extra)
                continue
            }
            let base = results[index]
            var days = base.days
            for (day, usage) in extra.days {
                guard let existing = days[day] else {
                    days[day] = usage
                    continue
                }
                var models = existing.models
                for row in usage.models {
                    if let same = models.firstIndex(where: { $0.model == row.model && $0.volumeUnit == row.volumeUnit }) {
                        models[same].merge(row)
                    } else {
                        models.append(row)
                    }
                }
                days[day] = DailyProviderUsage(
                    providerID: existing.providerID,
                    models: models,
                    volumeUnit: usage.volumeUnit,
                    fidelity: existing.fidelity == .exact ? usage.fidelity : existing.fidelity
                )
            }
            // Only what both sources cover is known in full.
            var coverage: DailyScanCoverage?
            if let ours = base.coverage, let theirs = extra.coverage {
                coverage = DailyScanCoverage(
                    from: max(ours.from, theirs.from),
                    through: min(ours.through, theirs.through),
                    sources: ours.sources.merging(theirs.sources) { max($0, $1) }
                )
            }
            results[index] = ProviderDailyScan(providerID: base.providerID, days: days, coverage: coverage)
        }
        return results
    }

    static func providerDailyScan(_ scan: LocalDailyUsageScan) -> ProviderDailyScan {
        ProviderDailyScan(
            providerID: scan.providerID,
            days: scan.days,
            coverage: scan.isComplete
                ? DailyScanCoverage(from: scan.coveredFrom, through: scan.coveredThrough, sources: scan.sources)
                : nil
        )
    }

    // MARK: - Aggregation types

    fileprivate struct ModelBucket {
        var input = 0
        var output = 0
        var cacheRead = 0
        var cacheWrite = 0
        var total = 0
        var requests = 0
        var cost = 0.0

        mutating func add(_ other: ModelBucket) {
            input += other.input
            output += other.output
            cacheRead += other.cacheRead
            cacheWrite += other.cacheWrite
            total += other.total
            requests += other.requests
            cost += other.cost
        }
    }

    /// Whole-number sums of requests that share a price, so the cost does not depend on file order.
    private struct PricedCounts {
        var input = 0
        var output = 0
        var cacheRead = 0
        var cacheWrite5m = 0
        var cacheWrite1h = 0
        var total = 0
        var webSearches = 0
        var requests = 0

        mutating func add(_ row: UsageLogRow) {
            input += Int(row.input)
            output += Int(row.output)
            cacheRead += Int(row.cacheRead)
            cacheWrite5m += Int(row.cacheWrite5m)
            cacheWrite1h += Int(row.cacheWrite1h)
            total += Int(row.total)
            webSearches += Int(row.webSearches)
            requests += Int(row.requests)
        }
    }

    /// Usage extracted from a single log line.
    private struct LineUsage {
        /// `key`, `time` and `model` are filled in when the line is stored.
        let passes: [(model: String, row: UsageLogRow)]
        let timestamp: Date?
        /// Stable per-request identity (Claude `message.id`|`requestId`, Codex `response_id`).
        var dedupKey: String? = nil
    }

    fileprivate struct WalkResult {
        var failedFiles = 0
        var enumerationFailed = false
        var oldestMtime: Date?
        var sources: [String: Double] = [:]
        var present = Set<String>()
        var files: [(path: String, file: UsageLogFile, isRouted: Bool)] = []
        /// Codex rollouts it has compressed since. macOS has no decoder for them.
        var compressedFiles = 0

        var succeeded: Bool { failedFiles == 0 && !enumerationFailed }
    }

    /// Usage of one provider found in one tool's logs.
    fileprivate struct ProviderDays {
        /// day-start epoch (local) -> (model -> bucket)
        var days: [Int: [String: ModelBucket]] = [:]
        var sources: [String: Double] = [:]
    }

    /// One tool's logs, split by the provider that answered.
    fileprivate struct ToolScan {
        let toolProviderID: String
        var providers: [String: ProviderDays] = [:]
        var walk = WalkResult()
        var cutoff: Date

        func dailyScan(_ providerID: String, now: Date) -> ProviderDailyScan {
            let found = providers[providerID] ?? ProviderDays()
            // The tool's own provider answers for every file, so a day without rows is known to be empty.
            let sources = providerID == toolProviderID ? walk.sources : found.sources
            return ProviderDailyScan(
                providerID: providerID,
                days: dailyProviderUsage(providerID: providerID, perDay: found.days, fidelity: walk.succeeded ? .exact : .partial),
                coverage: walk.succeeded
                    ? coverageRange(cutoff: cutoff, oldestSource: walk.oldestMtime, now: now, sources: sources)
                    : nil
            )
        }
    }

    struct TreeScan {
        fileprivate var tools: [ToolScan] = []
        fileprivate(set) var kiroProxyEntries: [KiroProxyUsageLedger.Entry] = []

        func costSnapshots(now: Date) -> [ProviderCostSnapshot] {
            tools.reduce(into: []) { results, tool in
                let snapshots = tool.providers.keys.sorted().compactMap { id in
                    LocalTokenCostScanner.costSnapshot(providerID: id, perDay: tool.providers[id]?.days ?? [:], now: now)
                }
                results = LocalTokenCostScanner.merging(results, with: snapshots)
            }
        }

        /// Whether some of the window's Codex sessions could not be read.
        var hasCompressedCodexLogs: Bool { tools.contains { $0.walk.compressedFiles > 0 } }

        func dailyScans(now: Date) -> [ProviderDailyScan] {
            tools.reduce(into: []) { results, tool in
                let ids = Set(tool.providers.keys).union([tool.toolProviderID])
                results = LocalTokenCostScanner.merging(results, with: ids.sorted().map { tool.dailyScan($0, now: now) })
            }
        }
    }

    private static let tailFingerprintLength = 64
    private static let readChunkSize = 1 << 20

    // MARK: - Scan

    /// Reads the Codex, Claude Code and Gemini CLI logs once.
    static func scanTrees(
        _ roots: UsageLogRoots,
        routing: UsageRouting,
        now: Date,
        historyDays: Int,
        cache: UsageScanCache,
        kiroLedger: [KiroProxyUsageLedger.Entry]? = nil
    ) -> TreeScan {
        var result = TreeScan()
        let cutoff = analyticsCutoffStart(now: now, historyDays: historyDays)
        var kiroEntries: [KiroProxyUsageLedger.Entry] = []
        for (providerID, folders) in [("codex", roots.codex), ("claude", roots.claude), ("gemini", roots.gemini)] {
            var tool = scanTool(providerID, folders: folders, routing: routing, cutoff: cutoff, cache: cache)
            if providerID == "claude" { kiroEntries = self.kiroEntries(in: tool.walk.files, since: cutoff) }
            tool.walk.files = []
            result.tools.append(tool)
        }
        result.kiroProxyEntries = LocalKiroCredits.mergeProxyEntries(
            ledger: kiroLedger ?? KiroProxyUsageLedger.read(since: cutoff),
            claudeLog: kiroEntries
        )
        return result
    }

    /// Daily rows for one provider tree, with coverage only when every file was readable.
    static func dailyScan(
        providerID: String,
        directories: [URL],
        now: Date = Date(),
        historyDays: Int = 30
    ) -> ProviderDailyScan {
        scanTool(
            providerID,
            folders: directories.map { .init(url: $0) },
            routing: UsageRouting(),
            cutoff: analyticsCutoffStart(now: now, historyDays: historyDays),
            cache: memoryCache
        ).dailyScan(providerID, now: now)
    }

    /// For scans of a folder given by the caller, which must not touch the app's saved cache.
    private static let memoryCache = UsageScanCache(url: nil)

    static func kiroProxyEntries(inClaudeDirectories directories: [URL], since: Date) -> [KiroProxyUsageLedger.Entry] {
        kiroEntries(
            in: walk("claude", folders: directories.map { .init(url: $0) }, cutoff: since, cache: memoryCache).files,
            since: since
        )
    }

    /// Kiro-proxied requests that Claude Code logged with a `kiro/` model prefix, as ledger entries.
    private static func kiroEntries(
        in files: [(path: String, file: UsageLogFile, isRouted: Bool)],
        since: Date
    ) -> [KiroProxyUsageLedger.Entry] {
        var winners: [String: KiroProxyUsageLedger.Entry] = [:]
        for (_, file, _) in files {
            for (key, entry) in file.details.kiroEntries where entry.timestamp >= since {
                if let existing = winners[key], existing.outputTokens >= entry.outputTokens { continue }
                winners[key] = entry
            }
        }
        return winners.values.sorted { ($0.timestamp, $0.id) < ($1.timestamp, $1.id) }
    }

    /// Drops every remembered parse of `dailyScan` and `kiroProxyEntries`.
    static func invalidateFileCache() {
        memoryCache.removeAll()
    }

    /// Covered days start after the oldest surviving source's last write: anything earlier
    /// may live in files the tool already pruned (Claude Code keeps ~30 days of transcripts).
    static func coverageRange(cutoff: Date, oldestSource: Date?, now: Date, sources: [String: Double]) -> DailyScanCoverage? {
        guard let oldestSource else { return nil }
        let calendar = Calendar.current
        let dayAfterOldest = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: oldestSource)) ?? oldestSource
        return DailyScanCoverage(
            from: UsageDayKey(date: max(calendar.startOfDay(for: cutoff), dayAfterOldest)),
            through: UsageDayKey(date: now),
            sources: sources
        )
    }

    private static func kiroDailyScan(
        now: Date,
        historyDays: Int,
        proxyEntries: [KiroProxyUsageLedger.Entry]
    ) -> ProviderDailyScan {
        let scan = LocalKiroCredits.dailyUsageScan(now: now, historyDays: historyDays, proxyEntries: proxyEntries)
        let coverage = scan.isComplete ? kiroSessionCoverage(now: now, historyDays: historyDays) : nil
        return ProviderDailyScan(providerID: "kiro", days: scan.days, coverage: coverage)
    }

    /// Kiro session files are plain JSON on disk, so a readable tree with no oversized file
    /// means `LocalKiroCredits` saw every in-window turn.
    private static func kiroSessionCoverage(now: Date, historyDays: Int) -> DailyScanCoverage? {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".kiro/sessions/cli")
        guard FileManager.default.fileExists(atPath: root.path) else { return nil }
        let cutoff = analyticsCutoffStart(now: now, historyDays: historyDays)
        var failed = false
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles],
            errorHandler: { _, _ in failed = true; return true }
        ) else { return nil }
        var oldest: Date?
        var sources: [String: Double] = [:]
        for case let url as URL in enumerator where url.pathExtension.lowercased() == "json" {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]) else {
                failed = true
                continue
            }
            guard values.isRegularFile == true, let mtime = values.contentModificationDate else { continue }
            oldest = min(oldest ?? mtime, mtime)
            guard mtime >= cutoff else { continue }
            if (values.fileSize ?? 0) >= 80_000_000 { failed = true }
            sources[url.standardizedFileURL.resolvingSymlinksInPath().path] = mtime.timeIntervalSince1970
        }
        guard !failed else { return nil }
        return coverageRange(cutoff: cutoff, oldestSource: oldest, now: now, sources: sources)
    }

    /// Reads every log file touched at or after `cutoff`, sorted by path.
    private static func walk(
        _ providerID: String,
        folders: [UsageLogRoots.Folder],
        cutoff: Date,
        cache: UsageScanCache
    ) -> WalkResult {
        let fileManager = FileManager.default
        var result = WalkResult()
        var rootPaths: [String] = []

        for folder in folders where fileManager.fileExists(atPath: folder.url.path) {
            let root = realURL(folder.url)
            rootPaths.append(root.path)
            var enumerationFailed = false
            guard let enumerator = fileManager.enumerator(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                options: [.skipsHiddenFiles],
                errorHandler: { _, _ in enumerationFailed = true; return true }
            ) else {
                result.enumerationFailed = true
                continue
            }

            for case let entry as URL in enumerator {
                let ext = entry.pathExtension.lowercased()
                if ext == "zst", entry.deletingPathExtension().pathExtension == "jsonl" {
                    let modified = try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                    if let modified, modified >= cutoff { result.compressedFiles += 1 }
                    continue
                }
                guard ext == "jsonl" || ext == "json" else { continue }

                var url = entry
                var values = try? url.resourceValues(
                    forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
                )
                if values?.isSymbolicLink == true {
                    url = realURL(entry)
                    values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey])
                }
                // De-dup overlapping roots / symlinks.
                let path = url.path
                guard result.present.insert(path).inserted else { continue }
                guard let values else {
                    result.failedFiles += 1
                    continue
                }
                guard values.isRegularFile != false else { continue }
                let modified = values.contentModificationDate ?? .distantPast
                result.oldestMtime = min(result.oldestMtime ?? modified, modified)

                // A file untouched since before the window cannot hold an in-window event.
                guard modified >= cutoff else { continue }

                result.sources[path] = modified.timeIntervalSince1970
                let size = values.fileSize ?? 0
                let known = cache.file(atPath: path).flatMap { $0.providerID == providerID ? $0 : nil }
                if let known, known.mtime == modified, known.size == size {
                    result.files.append((path, known, folder.isRouted))
                    continue
                }
                let parsed = autoreleasepool {
                    parseFile(url: url, providerID: providerID, mtime: modified, size: size, previous: known)
                }
                guard let parsed else {
                    result.failedFiles += 1
                    NSLog("[UsageScan] %@: could not read %@", providerID, url.lastPathComponent)
                    continue
                }
                cache.set(parsed, forPath: path)
                result.files.append((path, parsed, folder.isRouted))
            }
            if enumerationFailed { result.enumerationFailed = true }
        }
        cache.save(keeping: result.present, under: rootPaths)
        result.files.sort { $0.path < $1.path }
        return result
    }

    /// Adds up one tool's logs per provider, day and model.
    ///
    /// The totals and the date-indexed rows both build on this, so the two can never disagree
    /// about what a given day contains.
    private static func scanTool(
        _ providerID: String,
        folders: [UsageLogRoots.Folder],
        routing: UsageRouting,
        cutoff: Date,
        cache: UsageScanCache
    ) -> ToolScan {
        /// A model as answered by one provider, with what is needed to price it.
        struct Line {
            let providerID: String
            let model: String
            let prices: TokenPricingCatalog.PriceList
            /// Long-prompt thresholds in each period of `prices`.
            let thresholds: [[Int]]
        }
        var lines: [Line] = []
        var lineIDs: [String: Int] = [:]
        func lineID(rawModel: String, origin: UsageRouting.Origin, isRouted: Bool) -> Int? {
            // The Kiro ledger already holds what VibeRouter sent to Kiro.
            guard !isKiroProxyModel(rawModel) else { return nil }
            let owner = routing.provider(forModel: rawModel, origin: origin, isRouted: isRouted)
            let model = normalizeModel(rawModel) ?? rawModel
            let id = "\(owner)\n\(model)"
            if let known = lineIDs[id] { return known }
            let prices = TokenPricingCatalog.priceList(forModel: model)
            lines.append(Line(
                providerID: owner, model: model, prices: prices,
                thresholds: (0...prices.earlier.count).map { prices.rate(inPeriod: $0)?.longContextTiers.map(\.thresholdTokens) ?? [] }
            ))
            lineIDs[id] = lines.count - 1
            return lines.count - 1
        }

        var result = ToolScan(toolProviderID: providerID, cutoff: cutoff)
        result.walk = walk(providerID, folders: folders, cutoff: cutoff, cache: cache)

        // A forked or resumed file can hold a truncated mid-stream copy of a request;
        // keep the most complete copy rather than whichever file enumerates first.
        let cutoffTime = UInt32(clamping: Int(cutoff.timeIntervalSince1970))
        var kept: [(row: UsageLogRow, line: Int, file: Int)] = []
        var positions: [UInt64: Int] = [:]
        for (fileIndex, entry) in result.walk.files.enumerated() {
            var resolved: [Int: Int?] = [:]
            for row in entry.file.rows where row.time >= cutoffTime {
                let slot = Int(row.model) << 8 | Int(row.origin)
                let line: Int?
                if let known = resolved[slot] {
                    line = known
                } else {
                    line = lineID(
                        rawModel: entry.file.details.models[Int(row.model)],
                        origin: UsageRouting.Origin(rawValue: row.origin) ?? .unknown,
                        isRouted: entry.isRouted
                    )
                    resolved[slot] = .some(line)
                }
                guard let line else { continue }
                if let position = positions[row.key] {
                    let existing = kept[position].row
                    if (existing.output, existing.total) >= (row.output, row.total) { continue }
                    kept[position] = (row, line, fileIndex)
                } else {
                    positions[row.key] = kept.count
                    kept.append((row, line, fileIndex))
                }
            }
        }

        // Days start on a quarter hour in every timezone, so one lookup serves a quarter hour of rows.
        var dayOfQuarter: [UInt32: Int] = [:]
        struct PriceKey: Hashable, Comparable {
            let day: Int
            let line: Int
            let period: Int
            let tier: Int
            let billing: UInt8
            static func < (a: PriceKey, b: PriceKey) -> Bool {
                (a.day, a.line, a.period, a.tier, a.billing) < (b.day, b.line, b.period, b.tier, b.billing)
            }
        }
        var counts: [PriceKey: PricedCounts] = [:]
        for (row, line, fileIndex) in kept {
            let quarter = row.time / 900
            let day: Int
            if let known = dayOfQuarter[quarter] {
                day = known
            } else {
                day = dayKey(for: Date(timeIntervalSince1970: TimeInterval(row.time)))
                dayOfQuarter[quarter] = day
            }
            let prompt = row.promptTokens
            let period = lines[line].prices.period(at: Date(timeIntervalSince1970: TimeInterval(row.time)))
            let tier = lines[line].thresholds[period].reduce(0) { prompt > $1 ? $0 + 1 : $0 }
            counts[PriceKey(day: day, line: line, period: period, tier: tier, billing: row.billing), default: PricedCounts()].add(row)

            let owner = lines[line].providerID
            if owner != providerID {
                let path = result.walk.files[fileIndex].path
                result.providers[owner, default: ProviderDays()].sources[path] = result.walk.sources[path]
            }
        }

        for key in counts.keys.sorted() {
            guard let sum = counts[key] else { continue }
            let line = lines[key.line]
            var cost = 0.0
            if let rate = line.prices.rate(inPeriod: key.period) {
                cost = rate.costUSD(
                    input: sum.input,
                    output: sum.output,
                    cacheRead: sum.cacheRead,
                    cacheWrite: sum.cacheWrite5m,
                    cacheWrite1h: sum.cacheWrite1h,
                    promptTokens: key.tier == 0 ? nil : line.thresholds[key.period][key.tier - 1] + 1
                )
                cost *= TokenPricingCatalog.multiplier(
                    for: TokenPricingCatalog.Billing(code: key.billing),
                    model: line.model,
                    on: Date(timeIntervalSince1970: TimeInterval(key.day))
                )
                cost += Double(sum.webSearches) * TokenPricingCatalog.webSearchUSD
            }
            result.providers[line.providerID, default: ProviderDays()]
                .days[key.day, default: [:]][line.model, default: ModelBucket()]
                .add(ModelBucket(
                    input: sum.input,
                    output: sum.output,
                    cacheRead: sum.cacheRead,
                    cacheWrite: sum.cacheWrite5m + sum.cacheWrite1h,
                    total: sum.total,
                    requests: sum.requests,
                    cost: cost
                ))
        }
        return result
    }

    /// Converts raw day buckets into the shared date-indexed model.
    /// These trees carry per-event timestamps, so fidelity is `.exact` unless a file was unreadable.
    fileprivate static func dailyProviderUsage(
        providerID: String,
        perDay: [Int: [String: ModelBucket]],
        fidelity: DailyUsageFidelity
    ) -> [UsageDayKey: DailyProviderUsage] {
        var result: [UsageDayKey: DailyProviderUsage] = [:]
        for (day, models) in perDay {
            let rows = models
                .map { model, bucket in
                    DailyModelUsage(
                        model: model,
                        inputTokens: bucket.input,
                        outputTokens: bucket.output,
                        cacheReadTokens: bucket.cacheRead,
                        cacheWriteTokens: bucket.cacheWrite,
                        totalVolume: bucket.total,
                        estimatedCostUSD: bucket.cost,
                        requestCount: bucket.requests,
                        volumeUnit: .tokens
                    )
                }
                .sorted { $0.totalVolume != $1.totalVolume ? $0.totalVolume > $1.totalVolume : $0.model < $1.model }
            guard !rows.isEmpty else { continue }
            result[UsageDayKey(epoch: day)] = DailyProviderUsage(
                providerID: providerID,
                models: rows,
                volumeUnit: .tokens,
                fidelity: fidelity
            )
        }
        return result
    }

    fileprivate static func costSnapshot(
        providerID: String,
        perDay: [Int: [String: ModelBucket]],
        now: Date
    ) -> ProviderCostSnapshot? {
        let todayKey = dayKey(for: now)

        var totalBuckets: [String: ModelBucket] = [:]
        var sessionTokens = 0
        var sessionCost = 0.0
        var historyTokens = 0
        var historyCost = 0.0

        // Attribute "today" precisely; everything in the window feeds the rolling total.
        for day in perDay.keys.sorted() {
            let isToday = (day == todayKey)
            for (model, bucket) in (perDay[day] ?? [:]).sorted(by: { $0.key < $1.key }) {
                totalBuckets[model, default: ModelBucket()].add(bucket)
                historyTokens += bucket.total
                historyCost += bucket.cost
                if isToday {
                    sessionTokens += bucket.total
                    sessionCost += bucket.cost
                }
            }
        }

        let models = totalBuckets
            .map { key, bucket in
                ModelTokenUsage(
                    model: key,
                    inputTokens: bucket.input,
                    outputTokens: bucket.output,
                    cacheReadTokens: bucket.cacheRead,
                    cacheWriteTokens: bucket.cacheWrite,
                    totalTokens: bucket.total,
                    estimatedCostUSD: bucket.cost,
                    requestCount: bucket.requests
                )
            }
            .sorted { lhs, rhs in
                if lhs.totalTokens != rhs.totalTokens { return lhs.totalTokens > rhs.totalTokens }
                return lhs.model < rhs.model
            }

        guard historyTokens > 0 else { return nil }
        return ProviderCostSnapshot.make(
            providerID: providerID,
            sessionTokens: sessionTokens,
            sessionCostUSD: sessionCost,
            last30DaysTokens: historyTokens,
            last30DaysCostUSD: historyCost,
            models: models,
            updatedAt: now
        )
    }

    // MARK: - Per-file parse

    /// Byte offset the cached parse of `path` stopped at, for tests.
    static func cachedParsedOffset(forPath path: String) -> Int? {
        memoryCache.file(atPath: realURL(URL(fileURLWithPath: path)).path)?.details.parsedOffset
    }

    /// Append-only `.jsonl` logs resume from the last parsed offset when the bytes just
    /// before it are unchanged; anything else (rewrite, truncation) re-parses.
    private static func canResume(_ previous: UsageLogFile, url: URL, size: Int) -> Bool {
        let details = previous.details
        guard url.pathExtension.lowercased() == "jsonl",
              details.parsedOffset > 0,
              size >= details.parsedOffset,
              !details.tailFingerprint.isEmpty
        else { return false }
        let start = details.parsedOffset - details.tailFingerprint.count
        return readBytes(url: url, offset: start, count: details.tailFingerprint.count) == details.tailFingerprint
    }

    /// Nil when the file cannot be read.
    private static func parseFile(url: URL, providerID: String, mtime: Date, size: Int, previous: UsageLogFile?) -> UsageLogFile? {
        var file = UsageLogFile(
            providerID: providerID,
            mtime: mtime,
            size: size,
            details: .init(state: .init(currentModel: defaultModel(for: providerID)))
        )
        if let previous, canResume(previous, url: url, size: size) {
            file.details = previous.details
            file.rows = previous.rows
        }

        var builder = FileBuilder(file: file, name: url.lastPathComponent)
        let needles = prefilterNeedles(for: providerID)
        let end = forEachLine(url: url, from: file.details.parsedOffset) { base, count, trailing in
            if !trailing, !containsAny(base, count, needles) { return true }
            let object = try? JSONSerialization.jsonObject(with: Data(bytes: base, count: count))
            guard let object else { return !trailing }
            guard let json = object as? [String: Any], containsAny(base, count, needles) else { return true }
            consume(json, into: &builder)
            return true
        }
        guard let end else { return nil }

        file = builder.file
        file.details.parsedOffset = end
        let fingerprintLength = min(tailFingerprintLength, end)
        file.details.tailFingerprint = readBytes(url: url, offset: end - fingerprintLength, count: fingerprintLength) ?? Data()
        return file
    }

    /// Collects a file's rows; within one file the last line of a request wins.
    private struct FileBuilder {
        var file: UsageLogFile
        private let name: String
        private var positions: [UInt64: Int]
        private var modelIDs: [String: UInt16]

        init(file: UsageLogFile, name: String) {
            self.file = file
            self.name = name
            positions = Dictionary(file.rows.enumerated().map { ($1.key, $0) }, uniquingKeysWith: { $1 })
            modelIDs = Dictionary(file.details.models.enumerated().map { ($1, UInt16($0)) }, uniquingKeysWith: { $1 })
        }

        mutating func store(_ usage: LineUsage) {
            // Attribute to the moment the line was written (falls back to file mtime).
            let time = UInt32(clamping: Int((usage.timestamp ?? file.mtime).timeIntervalSince1970))
            for (index, pass) in usage.passes.enumerated() {
                var row = pass.row
                row.time = time
                row.model = modelID(pass.model)
                if let key = usage.dedupKey {
                    row.key = Self.hash(index == 0 ? key : "\(key)#\(index)")
                } else {
                    // No identity: the file name and the line's own figures tell a copied file from a new request.
                    row.key = Self.hash("\(name)|\(file.details.state.codexPrevCumulative)|\(file.rows.count)|\(time)|\(row.input)|\(row.output)")
                }
                if let position = positions[row.key] {
                    file.rows[position] = row
                } else {
                    positions[row.key] = file.rows.count
                    file.rows.append(row)
                }
            }
        }

        private mutating func modelID(_ model: String) -> UInt16 {
            if let known = modelIDs[model] { return known }
            guard let id = UInt16(exactly: file.details.models.count) else { return 0 }
            file.details.models.append(model)
            modelIDs[model] = id
            return id
        }

        /// FNV-1a. Swift's own hash changes with every launch, and these are stored.
        private static func hash(_ text: String) -> UInt64 {
            text.utf8.reduce(0xcbf2_9ce4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
        }
    }

    private static func consume(_ json: [String: Any], into builder: inout FileBuilder) {
        if let model = trackModel(from: json, providerID: builder.file.providerID) {
            builder.file.details.state.currentModel = model
        }

        let usage: LineUsage?
        switch builder.file.providerID {
        case "codex":
            usage = consumeCodex(json, state: &builder.file.details.state)
        case "claude":
            if let kiro = kiroProxyEntry(from: json, fallbackDate: builder.file.mtime) {
                builder.file.details.kiroEntries[kiro.key] = kiro.entry
                return
            }
            usage = extractClaudeUsage(from: json)
        default:
            usage = extractGeminiUsage(from: json, fallbackModel: builder.file.details.state.currentModel)
        }
        if let usage { builder.store(usage) }
    }

    /// Clamped, since a corrupt line must not trap.
    private static func row(
        input: Int,
        output: Int,
        cacheRead: Int = 0,
        cacheWrite5m: Int = 0,
        cacheWrite1h: Int = 0,
        total: Int,
        webSearches: Int = 0,
        origin: UsageRouting.Origin = .unknown,
        billing: TokenPricingCatalog.Billing = .standard,
        countsAsRequest: Bool = true
    ) -> UsageLogRow {
        UsageLogRow(
            key: 0,
            time: 0,
            input: UInt32(clamping: input),
            output: UInt32(clamping: output),
            cacheRead: UInt32(clamping: cacheRead),
            cacheWrite5m: UInt32(clamping: cacheWrite5m),
            cacheWrite1h: UInt32(clamping: cacheWrite1h),
            total: UInt32(clamping: total),
            webSearches: UInt16(clamping: webSearches),
            model: 0,
            origin: origin.rawValue,
            billing: billing.code,
            requests: countsAsRequest ? 1 : 0
        )
    }

    // MARK: - Streaming

    private static func prefilterNeedles(for providerID: String) -> [[UInt8]] {
        let strings: [String]
        switch providerID {
        case "codex": strings = ["token_count", "token_usage_record", "session_meta", "\"model", "\"service_tier\""]
        case "claude": strings = ["\"usage\""]
        default: strings = ["\"tokens\"", "\"model"]
        }
        return strings.map { Array($0.utf8) }
    }

    private static func containsAny(_ base: UnsafeRawPointer, _ count: Int, _ needles: [[UInt8]]) -> Bool {
        needles.contains { needle in
            needle.withUnsafeBytes { memmem(base, count, $0.baseAddress, needle.count) != nil }
        }
    }

    /// Streams newline-separated lines starting at `offset`. `body` returns whether the line
    /// was consumed; an unterminated final line that is not yet valid JSON is left for the
    /// next pass. Returns the offset just past the last consumed line, or nil on read error.
    private static func forEachLine(
        url: URL,
        from offset: Int,
        _ body: (UnsafeRawPointer, Int, Bool) -> Bool
    ) -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(offset))
        } catch {
            return nil
        }

        var buffer = Data()
        var bufferStart = offset
        while true {
            let chunk: Data
            do {
                chunk = try handle.read(upToCount: readChunkSize) ?? Data()
            } catch {
                return nil
            }
            if chunk.isEmpty { break }
            buffer.append(chunk)
            let consumed = buffer.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                var start = 0
                while start < raw.count, let hit = memchr(base + start, 0x0A, raw.count - start) {
                    let end = base.distance(to: UnsafeRawPointer(hit))
                    if end > start { _ = body(base + start, end - start, false) }
                    start = end + 1
                }
                return start
            }
            if consumed > 0 {
                buffer.removeSubrange(0..<consumed)
                bufferStart += consumed
            }
        }

        if !buffer.isEmpty {
            let consumedTrailing = buffer.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                return body(base, raw.count, true)
            }
            if consumedTrailing { bufferStart += buffer.count }
        }
        return bufferStart
    }

    /// Foundation's own resolver drops `/private`, which the folder enumerator keeps.
    private static func realURL(_ url: URL) -> URL {
        guard let real = realpath(url.path, nil) else { return url }
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real))
    }

    private static func readBytes(url: URL, offset: Int, count: Int) -> Data? {
        guard offset >= 0, count > 0, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(offset))
            return try handle.read(upToCount: count)
        } catch {
            return nil
        }
    }

    // MARK: - Per-provider extraction

    private static func defaultModel(for providerID: String) -> String {
        switch providerID {
        case "codex": return "codex-unknown"
        case "claude": return "claude"
        default: return "gemini-unknown"
        }
    }

    /// Returns a model name if this line *declares* one (turn_context / assistant), else nil.
    /// CodexBar: model lives on turn_context / session_meta; token_count lines use the last seen model.
    private static func trackModel(from json: [String: Any], providerID: String) -> String? {
        switch providerID {
        case "codex":
            let type = json["type"] as? String
            if let payload = json["payload"] as? [String: Any] {
                // session_meta / turn_context payload.model
                if let model = stringValue(payload, keys: ["model", "model_name"]) { return model }
                if let mode = payload["collaboration_mode"] as? [String: Any],
                   let settings = mode["settings"] as? [String: Any],
                   let model = stringValue(settings, keys: ["model"])
                {
                    return model
                }
                // Some builds nest model under info
                if let info = payload["info"] as? [String: Any], let model = stringValue(info, keys: ["model"]) { return model }
            }
            // Top-level model on turn_context events
            if type == "turn_context" || type == "session_meta" { return stringValue(json, keys: ["model"]) }
            return nil
        case "claude":
            return nil
        default:
            return stringValue(json, keys: ["model", "model_name", "modelName"])
        }
    }

    /// Codex: `token_usage_record` (exact per response) when the rollout has them, else the
    /// per-turn `token_count` delta. Replayed parent history in subagent and forked rollouts is skipped.
    private static func consumeCodex(_ json: [String: Any], state: inout UsageLogFile.ParseState) -> LineUsage? {
        let type = json["type"] as? String
        let payload = json["payload"] as? [String: Any]

        if let settings = payload?["thread_settings"] as? [String: Any] {
            state.codexServiceTier = stringValue(settings, keys: ["service_tier"])
        }

        if type == "session_meta" {
            if !state.codexSawSessionMeta {
                state.codexSawSessionMeta = true
                if let payload, payload["subagent_history_start_ordinal"] != nil {
                    state.codexHistoryStartOrdinal = intValue(payload, keys: ["subagent_history_start_ordinal"])
                } else if let payload, stringValue(payload, keys: ["forked_from_id"]) != nil {
                    state.codexSkipForkReplay = true
                    state.codexForkCreatedAtMs = uuidV7Milliseconds(stringValue(payload, keys: ["id"]))
                    let forkedAt = parseTimestamp(payload["timestamp"]) ?? parseTimestamp(json["timestamp"])
                    state.codexForkReplayDeadline = forkedAt?.addingTimeInterval(codexForkReplayBurst)
                }
            }
            return nil
        }

        if state.codexSkipForkReplay, endsForkReplay(json, type: type, payload: payload, state: state) {
            state.codexSkipForkReplay = false
        }

        let isReplay: Bool = {
            if state.codexSkipForkReplay { return true }
            guard let start = state.codexHistoryStartOrdinal, let ordinal = optionalInt(json["ordinal"]) else { return false }
            return ordinal < start
        }()

        if type == "token_usage_record" {
            guard !isReplay, let payload, let usage = payload["usage"] as? [String: Any] else { return nil }
            state.codexUsesRecords = true
            let model = stringValue(payload, keys: ["model"]) ?? state.currentModel
            let key = stringValue(payload, keys: ["response_id"]).map { "codex-response:\($0)" }
                ?? "codex-record:\(stringValue(payload, keys: ["thread_id"]) ?? "")|\(optionalInt(json["ordinal"]) ?? -1)|\(stringValue(json, keys: ["timestamp"]) ?? "")"
            return codexLineUsage(
                usage, model: model, tier: state.codexServiceTier, timestamp: parseTimestamp(json["timestamp"]), dedupKey: key
            )
        }

        guard type == "event_msg",
              let payload,
              (payload["type"] as? String) == "token_count",
              let info = payload["info"] as? [String: Any]
        else { return nil }

        if let total = info["total_token_usage"] as? [String: Any] {
            let cumulative = intValue(total, keys: ["total_tokens"])
            if cumulative == state.codexPrevCumulative { return nil }
            state.codexPrevCumulative = cumulative
        }
        // Use only the per-turn delta; total_token_usage is cumulative for the whole session.
        guard !isReplay, !state.codexUsesRecords, let last = info["last_token_usage"] as? [String: Any] else { return nil }

        let model = stringValue(payload, keys: ["model"]) ?? stringValue(info, keys: ["model"]) ?? state.currentModel
        return codexLineUsage(
            last, model: model, tier: state.codexServiceTier, timestamp: parseTimestamp(json["timestamp"]), dedupKey: nil
        )
    }

    /// A fork without a subagent ordinal opens with a replay of the parent's turns, written in one burst.
    private static let codexForkReplayBurst: TimeInterval = 60

    /// Replay ends at the first turn whose UUIDv7 id postdates the fork, or the first line written after the burst.
    private static func endsForkReplay(_ json: [String: Any], type: String?, payload: [String: Any]?, state: UsageLogFile.ParseState) -> Bool {
        if let deadline = state.codexForkReplayDeadline, let at = parseTimestamp(json["timestamp"]), at > deadline {
            return true
        }
        let startsTurn = type == "turn_context" || (type == "event_msg" && (payload?["type"] as? String) == "task_started")
        guard startsTurn, let forkMs = state.codexForkCreatedAtMs,
              let turnMs = uuidV7Milliseconds(payload.flatMap { stringValue($0, keys: ["turn_id"]) })
        else { return false }
        return turnMs >= forkMs
    }

    /// Unix milliseconds in the leading 48 bits of a version-7 UUID, else nil.
    static func uuidV7Milliseconds(_ raw: String?) -> Int64? {
        guard let raw else { return nil }
        let hex = raw.replacingOccurrences(of: "-", with: "")
        guard hex.count == 32, hex[hex.index(hex.startIndex, offsetBy: 12)] == "7" else { return nil }
        return Int64(hex.prefix(12), radix: 16)
    }

    /// `input_tokens` includes cached reads and cache writes.
    private static func codexLineUsage(
        _ usage: [String: Any],
        model: String,
        tier: String?,
        timestamp: Date?,
        dedupKey: String?
    ) -> LineUsage? {
        let inputTokens = intValue(usage, keys: ["input_tokens"])
        let cachedInput = min(inputTokens, intValue(usage, keys: ["cached_input_tokens", "cache_read_input_tokens"]))
        let cacheWrite = min(max(0, inputTokens - cachedInput), intValue(usage, keys: ["cache_write_input_tokens"]))
        let outputTokens = intValue(usage, keys: ["output_tokens"])
        var total = intValue(usage, keys: ["total_tokens"])
        if total == 0 { total = inputTokens + outputTokens }
        if total == 0 { return nil }

        let row = row(
            input: max(0, inputTokens - cachedInput - cacheWrite),
            output: outputTokens,
            cacheRead: cachedInput,
            cacheWrite5m: cacheWrite,
            total: total,
            billing: .init(openAITier: tier)
        )
        return LineUsage(passes: [(model, row)], timestamp: timestamp, dedupKey: dedupKey)
    }

    private static func isKiroProxyModel(_ raw: String) -> Bool {
        raw.lowercased().hasPrefix(KiroDirectProvider.modelPrefix)
    }

    /// Claude: per assistant message under `message.usage`.
    private static func extractClaudeUsage(from json: [String: Any]) -> LineUsage? {
        guard (json["type"] as? String) == "assistant",
              let message = json["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any]
        else { return nil }

        // Every id is a real model here; only Claude's internal `<synthetic>` messages are not.
        let model = stringValue(message, keys: ["model"]) ?? "claude"
        guard !model.hasPrefix("<"), !model.contains(" ") else { return nil }

        // Identity of the billed API request. Every content-block line of one turn (and any
        // copy in a resumed session's file) repeats it, so the scanner counts per key, not
        // per line. Keyless lines (very old logs) fall back to per-line counting.
        let messageID = stringValue(message, keys: ["id"])
        let requestID = stringValue(json, keys: ["requestId"])
        let origin: UsageRouting.Origin = messageID?.hasPrefix("resp_") == true ? .openAI : requestID != nil ? .anthropic : .unknown
        let passes = claudePasses(usage, model: model, origin: origin)
        guard !passes.isEmpty else { return nil }
        let dedupKey: String? = (messageID != nil || requestID != nil)
            ? "\(messageID ?? "")|\(requestID ?? "")"
            : nil

        return LineUsage(passes: passes, timestamp: parseTimestamp(json["timestamp"]), dedupKey: dedupKey)
    }

    /// Server-side fallback bills several sampling passes (`usage.iterations`), each on its own
    /// model; the top-level fields only describe the last one.
    private static func claudePasses(
        _ usage: [String: Any],
        model: String,
        origin: UsageRouting.Origin
    ) -> [(model: String, row: UsageLogRow)] {
        let billing = TokenPricingCatalog.Billing(
            claudeSpeed: stringValue(usage, keys: ["speed"]),
            tier: stringValue(usage, keys: ["service_tier"]),
            geo: stringValue(usage, keys: ["inference_geo"])
        )
        let searches = (usage["server_tool_use"] as? [String: Any]).map { intValue($0, keys: ["web_search_requests"]) } ?? 0

        func pass(_ usage: [String: Any], model: String, isLast: Bool) -> (model: String, row: UsageLogRow)? {
            let input = intValue(usage, keys: ["input_tokens"])
            let output = intValue(usage, keys: ["output_tokens"])
            let cacheRead = intValue(usage, keys: ["cache_read_input_tokens"])
            let writes = cacheWriteSplit(usage)
            let total = input + output + cacheRead + writes.fiveMinute + writes.oneHour
            guard total > 0 else { return nil }
            return (model, row(
                input: input,
                output: output,
                cacheRead: cacheRead,
                cacheWrite5m: writes.fiveMinute,
                cacheWrite1h: writes.oneHour,
                total: total,
                webSearches: isLast ? searches : 0,
                origin: origin,
                billing: billing,
                countsAsRequest: isLast
            ))
        }

        guard let iterations = usage["iterations"] as? [[String: Any]], iterations.count > 1 else {
            return pass(usage, model: model, isLast: true).map { [$0] } ?? []
        }
        return iterations.enumerated().compactMap { index, iteration in
            let own = stringValue(iteration, keys: ["model"]).flatMap { $0.hasPrefix("<") ? nil : $0 }
            return pass(iteration, model: own ?? model, isLast: index == iterations.count - 1)
        }
    }

    /// 5-minute vs 1-hour cache writes. Without a `cache_creation` breakdown every write is 5-minute.
    static func cacheWriteSplit(_ usage: [String: Any]) -> (fiveMinute: Int, oneHour: Int) {
        let flat = intValue(usage, keys: ["cache_creation_input_tokens", "cache_creation_tokens"])
        guard let breakdown = usage["cache_creation"] as? [String: Any] else { return (flat, 0) }
        let oneHour = intValue(breakdown, keys: ["ephemeral_1h_input_tokens"])
        let fiveMinute = intValue(breakdown, keys: ["ephemeral_5m_input_tokens"])
        let total = max(flat, fiveMinute + oneHour)
        return (total - oneHour, oneHour)
    }

    /// A `kiro/…` assistant line in a Claude Code transcript, as a Kiro ledger entry.
    private static func kiroProxyEntry(from json: [String: Any], fallbackDate: Date) -> (key: String, entry: KiroProxyUsageLedger.Entry)? {
        guard (json["type"] as? String) == "assistant",
              let message = json["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any],
              let rawModel = stringValue(message, keys: ["model"]),
              isKiroProxyModel(rawModel)
        else { return nil }
        let messageID = stringValue(message, keys: ["id"])
        guard let key = messageID ?? stringValue(json, keys: ["requestId"]) else { return nil }
        let upstream = String(rawModel.dropFirst(KiroDirectProvider.modelPrefix.count))
        let writes = cacheWriteSplit(usage)
        let entry = KiroProxyUsageLedger.Entry(
            id: "claude-log:\(key)",
            timestamp: parseTimestamp(json["timestamp"]) ?? fallbackDate,
            model: upstream.isEmpty ? rawModel : upstream,
            credits: nil,
            inputTokens: intValue(usage, keys: ["input_tokens"]),
            outputTokens: intValue(usage, keys: ["output_tokens"]),
            cacheReadTokens: intValue(usage, keys: ["cache_read_input_tokens"]),
            cacheWriteTokens: writes.fiveMinute + writes.oneHour,
            tokenSource: .claudeLog,
            contextUsagePercentage: nil,
            account: nil,
            accountUserHash: nil,
            claudeMessageID: messageID
        )
        return (key, entry)
    }

    /// Gemini CLI writes per-response lines as `{"type":"gemini","model":…,"timestamp":…,
    /// "tokens":{"input","output","cached","thoughts","tool","total"}}` — a TOP-LEVEL `tokens`
    /// object, not an OpenAI-style `usage` dict.
    private static func extractGeminiUsage(from json: [String: Any], fallbackModel: String) -> LineUsage? {
        guard (json["type"] as? String) == "gemini",
              let tokens = json["tokens"] as? [String: Any]
        else { return nil }
        let model = stringValue(json, keys: ["model"]) ?? fallbackModel
        let b = geminiTokenBreakdown(tokens)
        if b.total == 0 { return nil }
        let row = row(input: b.nonCachedInput, output: b.billedOutput, cacheRead: b.cacheRead, total: b.total)
        return LineUsage(
            passes: [(model, row)],
            timestamp: parseTimestamp(json["timestamp"]),
            // Gemini CLI rewrites the same assistant message with identical `tokens`.
            dedupKey: stringValue(json, keys: ["id"]).map { "gemini:\($0)" }
        )
    }

    /// Pure token math for a Gemini `tokens` object. `input` (promptTokenCount) already
    /// includes `cached`; `tool` (toolUsePromptTokenCount) is billed as input on top of it;
    /// thinking tokens (`thoughts`) are billed as output.
    static func geminiTokenBreakdown(_ tokens: [String: Any]) -> (nonCachedInput: Int, billedOutput: Int, cacheRead: Int, total: Int) {
        let rawInput = intValue(tokens, keys: ["input"])
        let cached = min(rawInput, intValue(tokens, keys: ["cached"]))
        let tool = intValue(tokens, keys: ["tool"])
        let output = intValue(tokens, keys: ["output"])
        let thoughts = intValue(tokens, keys: ["thoughts"])
        let nonCachedInput = max(0, rawInput - cached) + tool
        let billedOutput = output + thoughts
        let declared = intValue(tokens, keys: ["total"])
        let total = declared > 0 ? declared : rawInput + tool + output + thoughts
        return (nonCachedInput, billedOutput, cached, total)
    }

    // MARK: - Model helpers

    private static func normalizeModel(_ raw: String?) -> String? {
        TokenPricingCatalog.normalizeModelID(raw)
    }

    // MARK: - Primitive helpers

    private static func dayKey(for date: Date) -> Int {
        Int(Calendar.current.startOfDay(for: date).timeIntervalSince1970)
    }

    private static func parseTimestamp(_ value: Any?) -> Date? {
        if let s = value as? String, !s.isEmpty {
            return utcDate(s) ?? isoFormatterWithFraction.date(from: s) ?? isoFormatter.date(from: s)
        }
        if let ms = value as? Double {
            return Date(timeIntervalSince1970: ms > 1_000_000_000_000 ? ms / 1000 : ms)
        }
        if let ms = value as? Int {
            let d = Double(ms)
            return Date(timeIntervalSince1970: d > 1_000_000_000_000 ? d / 1000 : d)
        }
        return nil
    }

    /// `2026-09-28T10:00:00.000Z`, which every tool writes, without a formatter: reading a date is
    /// otherwise the most expensive step of a scan.
    static func utcDate(_ text: String) -> Date? {
        let bytes = Array(text.utf8)
        guard bytes.count >= 20, bytes.last == UInt8(ascii: "Z"), bytes[10] == UInt8(ascii: "T"),
              bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-"),
              bytes[13] == UInt8(ascii: ":"), bytes[16] == UInt8(ascii: ":")
        else { return nil }
        func number(_ range: Range<Int>) -> Int? {
            var value = 0
            for byte in bytes[range] {
                guard byte >= 48, byte <= 57 else { return nil }
                value = value * 10 + Int(byte - 48)
            }
            return value
        }
        guard let year = number(0..<4), let month = number(5..<7), let day = number(8..<10),
              let hour = number(11..<13), let minute = number(14..<16), let second = number(17..<19),
              (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second < 61
        else { return nil }
        var fraction = 0.0
        if bytes.count > 20 {
            guard bytes[19] == UInt8(ascii: "."), bytes.count <= 30, let digits = number(20..<(bytes.count - 1)) else { return nil }
            fraction = Double(digits) / pow(10, Double(bytes.count - 21))
        }
        // Days since 1970 in the proleptic Gregorian calendar, with years starting in March.
        let y = month <= 2 ? year - 1 : year
        let era = y / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        let days = era * 146_097 + dayOfEra - 719_468
        return Date(timeIntervalSince1970: Double(days * 86_400 + hour * 3_600 + minute * 60 + second) + fraction)
    }

    private static let isoFormatterWithFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static func intValue(_ dict: [String: Any], keys: [String]) -> Int {
        for key in keys {
            if let v = optionalInt(dict[key]) { return v }
        }
        return 0
    }

    private static func optionalInt(_ value: Any?) -> Int? {
        if let v = value as? Int { return v }
        if let v = value as? Double { return JSONNumber.int(from: v) }
        if let v = value as? NSNumber { return JSONNumber.int(from: v.doubleValue) }
        if let v = value as? String, let i = Int(v) { return i }
        if let v = value as? String, let d = Double(v) { return JSONNumber.int(from: d) }
        return nil
    }

    private static func stringValue(_ dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let v = dict[key] as? String, !v.isEmpty { return v }
        }
        return nil
    }
}
