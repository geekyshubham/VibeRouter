import XCTest
@testable import CLIProxyMenuBar

final class QuotaPoolTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func window(_ used: Double, minutes: Int?, resetsIn hours: Double?, label: String) -> RateWindow {
        RateWindow(usedPercent: used, windowMinutes: minutes, resetsAt: hours.map { now.addingTimeInterval($0 * 3600) }, label: label)
    }

    private func snapshot(_ id: String = "a.json", session: Double = 91, weekly: Double = 34, error: String? = nil,
                          refreshing: Bool = false, stale: Bool = false) -> ProviderUsageSnapshot {
        ProviderUsageSnapshot(id: id, providerID: "codex", windows: [
            window(session, minutes: 300, resetsIn: 2, label: "5-hour"),
            window(weekly, minutes: 10_080, resetsIn: 72, label: "Weekly"),
        ], updatedAt: now, errorMessage: error, isRefreshing: refreshing, isStale: stale)
    }

    func testTheFiveHourLimitCountsUntilItResets() throws {
        let account = try XCTUnwrap(QuotaHistoryStore.poolAccount(for: snapshot(), at: now))
        XCTAssertEqual(account.remaining, 9)
        XCTAssertEqual(account.longestRemaining, 66)

        let projection = QuotaPoolMath.project([account], burnPerHour: 1, now: now, horizon: 6 * 3600)
        XCTAssertEqual(projection.points.first?.remaining, 9)
        let reset = try XCTUnwrap(projection.resets.first)
        XCTAssertEqual(reset.at, now.addingTimeInterval(2 * 3600))
        XCTAssertEqual(reset.remainingAfter, 64, accuracy: 0.01)

        let later = try XCTUnwrap(QuotaHistoryStore.poolAccount(for: snapshot(), at: now.addingTimeInterval(3 * 3600)))
        XCTAssertEqual(later.remaining, 66, "The 5-hour limit has reset since the check")
    }

    func testAnAccountOutOfItsFiveHourLimitIsEmptyNow() throws {
        let blocked = try XCTUnwrap(QuotaHistoryStore.poolAccount(for: snapshot(session: 100), at: now))
        let open = try XCTUnwrap(QuotaHistoryStore.poolAccount(for: snapshot(session: 0, weekly: 50), at: now))
        let projection = QuotaPoolMath.project([blocked, open], burnPerHour: 10, now: now, horizon: 3600)
        XCTAssertEqual(projection.points.first?.remaining, 50)
        XCTAssertEqual(projection.firstEmptyAt, now)
        XCTAssertEqual(try XCTUnwrap(projection.points.last?.remaining), 40, accuracy: 0.01)
    }

    func testARefreshOrAFailedCheckKeepsTheAccount() {
        let all = [snapshot("a"), snapshot("b", refreshing: true), snapshot("c", error: "Could not reach OpenAI.", stale: true),
                   ProviderUsageSnapshot(id: "d", providerID: "codex", errorMessage: "Sign in again")]
        XCTAssertEqual(QuotaHistoryStore.pools(from: all, at: now)["codex"]?.count, 3)
    }

    func testExtraUsageAndOtherCloudCodePoolsDoNotEmptyAnAccount() {
        let extra = ProviderUsageSnapshot(id: "a", providerID: "claude", windows: [
            window(20, minutes: 10_080, resetsIn: 72, label: "Weekly"),
            window(100, minutes: 43_200, resetsIn: 200, label: RateWindow.extraUsageLabel),
        ])
        XCTAssertEqual(QuotaHistoryStore.poolAccount(for: extra, at: now)?.remaining, 80)

        func group(_ name: String, _ used: Double) -> ProviderUsageSubAccount {
            ProviderUsageSubAccount(id: name, title: name, subtitle: nil, planType: nil,
                                    windows: [window(used, minutes: 10_080, resetsIn: 72, label: "\(name) · Weekly")], errorMessage: nil)
        }
        let cloudCode = ProviderUsageSnapshot(id: "b", providerID: "antigravity", subAccounts: [group("Claude/GPT", 100), group("Gemini", 30)])
        XCTAssertEqual(QuotaHistoryStore.poolAccount(for: cloudCode, at: now)?.remaining, 70)
        XCTAssertEqual(cloudCode.headlineUsedPercent(at: now), 30)
    }

    /// 5-hour limits refill several times a day, so counting them as burn would empty every weekly pool.
    @MainActor
    func testBurnIsMeasuredOnTheLongestLimit() async throws {
        let store = QuotaHistoryStore()
        for step in 0...10 {
            let at = now.addingTimeInterval(Double(step) * 360 - 3600)
            store.record([snapshot(session: 50 + Double(step) * 4, weekly: 10 + Double(step))], now: at)
        }
        let samples = store.samples["codex"] ?? []
        XCTAssertEqual(samples.last?.remaining, 10)
        XCTAssertEqual(try XCTUnwrap(QuotaPoolMath.burnPerHour(samples, over: 3, now: now)), 10, accuracy: 0.01)
    }

    @MainActor
    func testFrequentChecksKeepAddingSamplesAndOldOnesAreThinned() async {
        let store = QuotaHistoryStore()
        for minute in stride(from: 0.0, through: 3 * 1440, by: 3) {
            store.record([snapshot(session: 0, weekly: 5)], now: now.addingTimeInterval(minute * 60))
        }
        let end = now.addingTimeInterval(3 * 86_400)
        let samples = store.samples["codex"] ?? []
        let recent = samples.filter { end.timeIntervalSince($0.at) <= 86_400 }.count
        XCTAssertGreaterThan(recent, 200)
        XCTAssertLessThan(samples.count - recent, 110)

        store.record([snapshot(stale: true)], now: end.addingTimeInterval(3600))
        XCTAssertEqual(store.samples["codex"]?.count, samples.count, "Nothing new was read")
    }

    func testSamplesFromOlderVersionsStillLoad() throws {
        let old = Data(#"[{"at":0,"remaining":120,"capacity":200},{"at":3600,"remaining":100,"capacity":200}]"#.utf8)
        let samples = try JSONDecoder().decode([QuotaPoolSample].self, from: old)
        XCTAssertEqual(QuotaPoolMath.burnPerHour(samples, over: 3, now: samples[1].at), 20)
    }
}
