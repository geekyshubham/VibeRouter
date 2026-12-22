import XCTest
@testable import CLIProxyMenuBar

/// Sessions count wherever VibeRouter keeps them, for the provider that answered, once each.
/// Everything here is synthetic and lives in a temporary folder.
final class LocalUsageRoutingTests: XCTestCase {
    private let home: URL = {
        RemotePricingCatalog.replaceRatesForTesting([:])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("routing-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    private let now = ISO8601DateFormatter().date(from: "2026-12-10T18:00:00Z")!

    deinit { try? FileManager.default.removeItem(at: home) }

    // MARK: - Fixtures

    private func write(_ path: String, _ lines: [[String: Any]]) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let text = try lines.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n")
        try Data((text + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
    }

    private func reply(
        _ id: String,
        model: String,
        requestID: String? = nil,
        tokens: Int = 100,
        usage extra: [String: Any] = [:]
    ) -> [String: Any] {
        var usage: [String: Any] = ["input_tokens": tokens, "output_tokens": 0]
        usage.merge(extra) { $1 }
        var line: [String: Any] = [
            "type": "assistant", "timestamp": "2026-12-10T10:00:00.000Z",
            "message": ["id": id, "model": model, "usage": usage],
        ]
        line["requestId"] = requestID
        return line
    }

    private func turn(_ tokens: Int, cumulative: Int, second: Int) -> [String: Any] {
        [
            "timestamp": String(format: "2026-12-10T10:00:%02d.000Z", second), "type": "event_msg",
            "payload": ["type": "token_count", "info": [
                "total_token_usage": ["total_tokens": cumulative],
                "last_token_usage": ["input_tokens": tokens, "output_tokens": 0, "total_tokens": tokens],
            ]],
        ]
    }

    private func instance(_ provider: ServiceType, folder: String) -> ManagedAppInstance {
        var instance = ManagedAppInstance.make(name: folder, provider: provider, userDataDir: home.appendingPathComponent(folder))
        instance.surface = ManagedAppInstance.Surface.terminal.rawValue
        return instance
    }

    private func scan(
        _ instances: [ManagedAppInstance] = [],
        routing: UsageRouting = UsageRouting(),
        cache: UsageScanCache = UsageScanCache(url: nil)
    ) -> LocalTokenCostScanner.TreeScan {
        LocalTokenCostScanner.scanTrees(
            .make(home: home, instances: instances), routing: routing, now: now, historyDays: 30, cache: cache, kiroLedger: []
        )
    }

    private func tokens(_ scan: LocalTokenCostScanner.TreeScan) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: scan.costSnapshots(now: now).map { ($0.providerID, $0.last30DaysTokens) })
    }

    // MARK: - Folders

    func testIsolatedInstancesAndTheRoutedLauncherCount() throws {
        try write(".claude/projects/p/a.jsonl", [reply("msg_1", model: "claude-opus-5-6", requestID: "r1", tokens: 1)])
        try write(".claude-viberouter/projects/p/b.jsonl", [reply("msg_2", model: "claude-opus-5-6", requestID: "r2", tokens: 20)])
        try write("work-claude/projects/p/c.jsonl", [reply("msg_3", model: "claude-opus-5-6", requestID: "r3", tokens: 300)])
        try write(".codex/sessions/2026/12/10/rollout-a.jsonl", [turn(5, cumulative: 5, second: 1)])
        try write("work-codex/sessions/2026/12/10/rollout-b.jsonl", [turn(60, cumulative: 60, second: 1)])

        let all = scan([instance(.claude, folder: "work-claude"), instance(.codex, folder: "work-codex")])
        XCTAssertEqual(tokens(all), ["claude": 321, "codex": 65])
        XCTAssertEqual(tokens(scan()), ["claude": 21, "codex": 5], "folders of other instances are not guessed at")
    }

    func testASessionCopiedIntoAnInstanceCountsOnce() throws {
        let shared = [reply("msg_1", model: "claude-opus-5-6", requestID: "r1", tokens: 7)]
        try write(".claude/projects/p/a.jsonl", shared)
        try write("work-claude/projects/p/a.jsonl", shared + [reply("msg_2", model: "claude-opus-5-6", requestID: "r2", tokens: 30)])
        // Rollouts have no request ids before `token_usage_record`, so the copy is told by its name and figures.
        let turns = [turn(5, cumulative: 5, second: 1), turn(6, cumulative: 11, second: 2)]
        try write(".codex/sessions/2026/12/10/rollout-a.jsonl", turns)
        try write("work-codex/sessions/2026/12/10/rollout-a.jsonl", turns + [turn(40, cumulative: 51, second: 3)])

        let all = scan([instance(.claude, folder: "work-claude"), instance(.codex, folder: "work-codex")])
        XCTAssertEqual(tokens(all), ["claude": 37, "codex": 51])
    }

    // MARK: - Who answered

    func testRoutedRepliesBelongToTheProviderThatAnswered() throws {
        try write(".claude-viberouter/projects/p/a.jsonl", [
            reply("resp_1", model: "gpt-6-sol", tokens: 1),
            reply("msg_1", model: "claude-opus-5-6", requestID: "r1", tokens: 2),
            reply("msg_2", model: "claude-opus-4-6-thinking", tokens: 4),
            reply("msg_3", model: "gemini-3.8-flash", tokens: 8),
            reply("msg_4", model: "glm-5.2", tokens: 16),
            reply("msg_5", model: "deepseek-v4-pro", tokens: 32),
            reply("msg_6", model: "brand-new-model", tokens: 64),
            reply("msg_7", model: "kiro/claude-sonnet-4.5", tokens: 128),
            reply("msg_8", model: "<synthetic>", tokens: 256),
        ])
        let routing = UsageRouting(
            modelsByProvider: ["deepseek": ["deepseek-v4-pro", "gpt-6-sol"]], reservedModels: ["gpt-6-sol"], hasAntigravityLogin: true
        )
        let result = scan(routing: routing)
        XCTAssertEqual(tokens(result), ["codex": 1, "claude": 2, "antigravity": 12, "zai": 16, "deepseek": 32, "other": 64])
        XCTAssertEqual(result.kiroProxyEntries.map(\.inputTokens), [128], "Kiro replies go to the Kiro ledger only")

        // The day view reports the same figures as the totals.
        let daily = Dictionary(uniqueKeysWithValues: result.dailyScans(now: now).map {
            ($0.providerID, $0.days.values.reduce(0) { $0 + $1.totalVolume })
        }).filter { $0.value > 0 }
        XCTAssertEqual(daily, tokens(result))
    }

    func testOwnClaudeSessionsStayClaudeWithoutARequestID() throws {
        try write(".claude/projects/p/a.jsonl", [reply("msg_1", model: "claude-opus-4-1", tokens: 9)])
        XCTAssertEqual(tokens(scan(routing: UsageRouting(hasAntigravityLogin: true))), ["claude": 9])
    }

    func testRoutedUsageJoinsAProvidersOwnTotals() {
        let own = ProviderCostSnapshot.make(
            providerID: "antigravity", sessionTokens: 10, sessionCostUSD: 1, last30DaysTokens: 100, last30DaysCostUSD: 5,
            models: [ModelTokenUsage(model: "m", inputTokens: 100, outputTokens: 0, cacheReadTokens: 0, totalTokens: 100, estimatedCostUSD: 5, requestCount: 1)]
        )
        let routed = ProviderCostSnapshot.make(
            providerID: "antigravity", sessionTokens: 1, sessionCostUSD: 2, last30DaysTokens: 3, last30DaysCostUSD: 4,
            models: [ModelTokenUsage(model: "m", inputTokens: 3, outputTokens: 0, cacheReadTokens: 0, totalTokens: 3, estimatedCostUSD: 4, requestCount: 1)]
        )
        let merged = LocalTokenCostScanner.merging([own], with: [routed])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.last30DaysTokens, 103)
        XCTAssertEqual(merged.first?.sessionTokens, 11)
        XCTAssertEqual(merged.first?.models.map(\.totalTokens) ?? [], [103])

        // Estimates never enter an exact headline.
        let estimate = ProviderCostSnapshot.make(
            providerID: "antigravity", sessionTokens: 0, sessionCostUSD: 0, last30DaysTokens: 9_999, last30DaysCostUSD: 0,
            models: [ModelTokenUsage(
                model: "m", inputTokens: 9_999, outputTokens: 0, cacheReadTokens: 0, totalTokens: 9_999, estimatedCostUSD: 0,
                requestCount: 1, volumeUnit: .estimatedTokens
            )],
            volumeUnit: .estimatedTokens
        )
        let mixed = LocalTokenCostScanner.merging([estimate], with: [routed]).first
        XCTAssertEqual(mixed?.last30DaysTokens, 3)
        XCTAssertEqual(mixed?.volumeUnit, .tokens)
        XCTAssertEqual(mixed?.estimatedTokens30d, 9_999)
    }

    // MARK: - Tiers and extras

    func testFastModeBatchRegionAndWebSearchesArePriced() throws {
        func cost(_ usage: [String: Any]) throws -> Double {
            try write(".claude/projects/p/a.jsonl", [reply("msg_\(UUID().uuidString)", model: "claude-opus-5-6", requestID: "r", tokens: 1_000_000, usage: usage)])
            return try XCTUnwrap(scan().costSnapshots(now: now).first?.last30DaysCostUSD)
        }
        XCTAssertEqual(try cost(["speed": "standard", "service_tier": "standard"]), 4, accuracy: 1e-9)
        XCTAssertEqual(try cost(["speed": "fast"]), 8, accuracy: 1e-9)
        XCTAssertEqual(try cost(["service_tier": "batch"]), 2, accuracy: 1e-9)
        XCTAssertEqual(try cost(["inference_geo": "us"]), 4.4, accuracy: 1e-9)
        XCTAssertEqual(try cost(["server_tool_use": ["web_search_requests": 3]]), 4.03, accuracy: 1e-9)
    }

    func testCodexTierAppliesFromTheTurnItWasChosen() throws {
        func tier(_ name: String) -> [String: Any] {
            ["type": "event_msg", "payload": ["type": "thread_settings_applied", "thread_settings": ["service_tier": name]]]
        }
        try write(".codex/sessions/rollout-a.jsonl", [
            ["type": "turn_context", "payload": ["model": "gpt-6-sol"]],
            tier("default"), turn(100_000, cumulative: 100_000, second: 1),
            tier("fast"), turn(100_000, cumulative: 200_000, second: 2),
        ])
        let snapshot = try XCTUnwrap(scan().costSnapshots(now: now).first)
        XCTAssertEqual(snapshot.last30DaysCostUSD ?? -1, 0.2 + 0.4, accuracy: 1e-9)
    }

    func testUnknownModelKeepsItsTokensAndCostsNothing() throws {
        try write(".claude/projects/p/a.jsonl", [reply("msg_1", model: "claude-opus-9", requestID: "r1", tokens: 5_000_000)])
        let snapshot = try XCTUnwrap(scan().costSnapshots(now: now).first)
        XCTAssertEqual(snapshot.last30DaysTokens, 5_000_000)
        XCTAssertEqual(snapshot.last30DaysCostUSD, 0)
        XCTAssertTrue(TokenPricingCatalog.isUnpriced(snapshot.models.first?.model))
    }

    func testCompressedRolloutsUseTheDaysRecordedBefore() throws {
        try write(".codex/sessions/rollout-a.jsonl", [["type": "turn_context", "payload": ["model": "gpt-6-sol"]], turn(5, cumulative: 5, second: 1)])
        XCTAssertFalse(scan().hasCompressedCodexLogs)
        let old = home.appendingPathComponent(".codex/sessions/rollout-old.jsonl.zst")
        try Data([0x28, 0xB5, 0x2F, 0xFD]).write(to: old)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-5 * 86_400)], ofItemAtPath: old.path)

        func day(_ key: String, _ tokens: Int) -> DailyUsageSummary {
            DailyUsageSummary(day: UsageDayKey(value: key), providers: [DailyProviderUsage(
                providerID: "codex",
                models: [DailyModelUsage(
                    model: "gpt-6-sol", inputTokens: tokens, outputTokens: 0, cacheReadTokens: 0, totalVolume: tokens,
                    estimatedCostUSD: 1, requestCount: 1, volumeUnit: .tokens
                )],
                volumeUnit: .tokens, fidelity: .exact
            )])
        }
        let trees = scan()
        XCTAssertTrue(trees.hasCompressedCodexLogs)
        let today = UsageDayKey(date: ISO8601DateFormatter().date(from: "2026-12-10T10:00:00Z")!).value
        let snapshot = LocalTokenCostScanner.codexSnapshot(trees, remembered: [day("2026-12-05", 700), day(today, 3)], now: now)
        XCTAssertEqual(snapshot.last30DaysTokens, 705, "a recorded day fills a gap and never lowers a fresh count")
        XCTAssertEqual(snapshot.notice, LocalTokenCostScanner.compressedCodexNotice)
    }

    // MARK: - Saved counts

    func testCountsSurviveARestartWithoutTheLogs() throws {
        let store = home.appendingPathComponent("cache/usage-scan.sqlite")
        let path = ".claude-viberouter/projects/p/a.jsonl"
        try write(path, [
            reply("resp_1", model: "gpt-6-sol", tokens: 11), reply("msg_1", model: "kiro/claude-sonnet-4.5", tokens: 5),
        ])
        let first = scan(cache: UsageScanCache(url: store))
        XCTAssertEqual(tokens(first), ["codex": 11])

        // Same size and date but different content: only a saved count can still answer 11.
        let url = home.appendingPathComponent(path)
        let size = try Data(contentsOf: url).count
        try Data(repeating: 0x20, count: size).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
        let restarted = scan(cache: UsageScanCache(url: store))
        XCTAssertEqual(tokens(restarted), ["codex": 11])
        XCTAssertEqual(restarted.kiroProxyEntries, first.kiroProxyEntries)

        // A log that is gone stops counting, also after the next restart.
        try FileManager.default.removeItem(at: url)
        XCTAssertEqual(tokens(scan(cache: UsageScanCache(url: store))), [:])
    }

    func testAppendedLinesAreAddedAfterARestart() throws {
        let store = home.appendingPathComponent("cache/usage-scan.sqlite")
        let path = ".codex/sessions/rollout-a.jsonl"
        let meta: [String: Any] = ["type": "turn_context", "payload": ["model": "gpt-6-sol"]]
        try write(path, [meta, turn(5, cumulative: 5, second: 1)])
        _ = scan(cache: UsageScanCache(url: store))
        try write(path, [meta, turn(5, cumulative: 5, second: 1), turn(8, cumulative: 13, second: 2)])
        let snapshot = try XCTUnwrap(scan(cache: UsageScanCache(url: store)).costSnapshots(now: now).first)
        XCTAssertEqual(snapshot.last30DaysTokens, 13)
        XCTAssertEqual(snapshot.models.map(\.model), ["gpt-6-sol"], "the model named before the restart still applies")
    }

    func testADamagedCacheIsReplaced() throws {
        let store = home.appendingPathComponent("cache/usage-scan.sqlite")
        try FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 8_192).write(to: store)
        try write(".claude/projects/p/a.jsonl", [reply("msg_1", model: "claude-opus-5-6", requestID: "r1", tokens: 3)])
        XCTAssertEqual(tokens(scan(cache: UsageScanCache(url: store))), ["claude": 3])
        XCTAssertNotNil(UsageScanCache(url: store).file(atPath: try XCTUnwrap(realPath(".claude/projects/p/a.jsonl"))))
    }

    private func realPath(_ path: String) -> String? {
        realpath(home.appendingPathComponent(path).path, nil).map { String(cString: $0) }
    }

    // MARK: - Activity and dates

    func testActivityCheckFindsOnlyNewerLogs() throws {
        try write(".claude-viberouter/projects/p/a.jsonl", [reply("msg_1", model: "claude-opus-5-6")])
        let roots = UsageLogRoots(claude: [.init(url: home.appendingPathComponent(".claude-viberouter/projects/p/a.jsonl"))])
        XCTAssertTrue(roots.hasActivity(since: now.addingTimeInterval(-60), otherSources: []))
        XCTAssertFalse(roots.hasActivity(since: now.addingTimeInterval(60), otherSources: []))
        let folder = UsageLogRoots(claude: [.init(url: home.appendingPathComponent(".claude-viberouter"))])
        XCTAssertTrue(folder.hasActivity(since: .distantFuture, otherSources: [], budget: 1), "too large to check means scan")
    }

    func testFastDateReadingMatchesTheFormatter() {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for text in ["2026-12-10T10:00:00.000Z", "2024-02-29T23:59:59.999Z", "2000-03-01T00:00:00.500Z", "1999-12-31T12:34:56.123Z"] {
            XCTAssertEqual(LocalTokenCostScanner.utcDate(text)?.timeIntervalSince1970 ?? -1, formatter.date(from: text)!.timeIntervalSince1970, accuracy: 0.001, text)
        }
        XCTAssertEqual(LocalTokenCostScanner.utcDate("2026-01-01T00:00:00Z")?.timeIntervalSince1970, 1_767_225_600)
        for text in ["", "2026-12-10", "2026-12-10T10:00:00+02:00", "2026-13-10T10:00:00Z", "yesterday at ten o'clock Z"] {
            XCTAssertNil(LocalTokenCostScanner.utcDate(text), text)
        }
    }
}
