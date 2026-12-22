import XCTest
@testable import CLIProxyMenuBar

final class UsageForecastTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let forecast = UsageForecast()

    private func fiveHour(_ used: Double, resetsIn hours: Double) -> RateWindow {
        RateWindow(usedPercent: used, windowMinutes: 300, resetsAt: now.addingTimeInterval(hours * 3600), label: "5-hour")
    }

    private func record(_ windows: [RateWindow], minutesAgo: Double, stale: Bool = false, id: String = "a.json") {
        let at = now.addingTimeInterval(-minutesAgo * 60)
        forecast.record([ProviderUsageSnapshot(id: id, providerID: "claude", windows: windows, updatedAt: at, isStale: stale)], now: at)
    }

    private func hoursLeft(_ window: RateWindow, id: String = "a.json") -> Double? {
        forecast.runsOutAt(accountID: id, window: window, now: now).map { $0.timeIntervalSince(now) / 3600 }
    }

    func testSteadyUseGivesATime() throws {
        for step in 0...10 { record([fiveHour(40 + Double(step), resetsIn: 4)], minutesAgo: 50 - Double(step) * 5) }
        // 10% in 50 minutes, 50% left.
        XCTAssertEqual(try XCTUnwrap(hoursLeft(fiveHour(50, resetsIn: 5))), 50 / 12, accuracy: 0.01)
        XCTAssertNil(hoursLeft(fiveHour(50, resetsIn: 3)), "It resets first")
        XCTAssertNil(hoursLeft(fiveHour(50, resetsIn: 5), id: "b.json"), "Another account has no readings")
    }

    func testTooLittleHistoryOrNoUseGivesNothing() {
        XCTAssertNil(hoursLeft(fiveHour(50, resetsIn: 4)))
        record([fiveHour(40, resetsIn: 4)], minutesAgo: 10)
        record([fiveHour(50, resetsIn: 4)], minutesAgo: 0)
        XCTAssertNil(hoursLeft(fiveHour(50, resetsIn: 4)), "Ten minutes say nothing about the next hours")

        record([fiveHour(30, resetsIn: 4)], minutesAgo: 40, id: "idle.json")
        record([fiveHour(30, resetsIn: 4)], minutesAgo: 0, id: "idle.json")
        XCTAssertNil(hoursLeft(fiveHour(30, resetsIn: 4), id: "idle.json"))
        XCTAssertNil(hoursLeft(fiveHour(100, resetsIn: 4)), "Already used up")
    }

    /// Taking the drop at the reset at face value would give a negative or a far too slow pace.
    func testAResetIsNotNegativeUse() throws {
        record([fiveHour(80, resetsIn: -0.5)], minutesAgo: 50)
        record([fiveHour(90, resetsIn: -0.5)], minutesAgo: 35)
        record([fiveHour(5, resetsIn: 4.5)], minutesAgo: 20)
        record([fiveHour(25, resetsIn: 4.5)], minutesAgo: 0)
        // 10 before the reset, 25 after it, in 50 minutes.
        XCTAssertEqual(try XCTUnwrap(hoursLeft(fiveHour(25, resetsIn: 4.5))), 75 / 42, accuracy: 0.01)
    }

    func testStaleLimitsAreNotReadings() {
        record([fiveHour(40, resetsIn: 4)], minutesAgo: 50)
        record([fiveHour(60, resetsIn: 4)], minutesAgo: 0, stale: true)
        XCTAssertNil(hoursLeft(fiveHour(60, resetsIn: 4)))
    }

    /// Refreshing every minute must not keep replacing the same reading.
    func testFrequentChecksStillBuildHistory() throws {
        for minute in 0...50 { record([fiveHour(Double(minute), resetsIn: 4.5)], minutesAgo: 50 - Double(minute)) }
        XCTAssertEqual(try XCTUnwrap(hoursLeft(fiveHour(50, resetsIn: 4.5))), 50 / 60, accuracy: 0.01)
    }

    func testWorkspacesWithTheSameLimitNamesAreKeptApart() throws {
        func snapshot(_ go: Double, _ team: Double, minutesAgo: Double) -> ProviderUsageSnapshot {
            let subs = [("go", go), ("team", team)].map {
                ProviderUsageSubAccount(id: $0.0, title: $0.0, subtitle: nil, planType: nil, windows: [fiveHour($0.1, resetsIn: 4.5)], errorMessage: nil)
            }
            return ProviderUsageSnapshot(id: "a.json", providerID: "codex", subAccounts: subs, updatedAt: now.addingTimeInterval(-minutesAgo * 60))
        }
        forecast.record([snapshot(10, 40, minutesAgo: 30)], now: now.addingTimeInterval(-1800))
        forecast.record([snapshot(10, 60, minutesAgo: 0)], now: now)
        XCTAssertNil(hoursLeft(fiveHour(10, resetsIn: 4.5)))
        XCTAssertEqual(try XCTUnwrap(hoursLeft(fiveHour(60, resetsIn: 4.5))), 1, accuracy: 0.01)
    }

    func testReadingsSurviveARestart() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("pace.json")
        for (used, minutes) in [(20.0, 30.0), (40.0, 0.0)] {
            let at = now.addingTimeInterval(-minutes * 60)
            UsageForecast(file: file).record([ProviderUsageSnapshot(id: "a.json", providerID: "claude", windows: [fiveHour(used, resetsIn: 4)], updatedAt: at)], now: at)
        }
        let runsOut = UsageForecast(file: file).runsOutAt(accountID: "a.json", window: fiveHour(40, resetsIn: 4), now: now)
        XCTAssertEqual(try XCTUnwrap(runsOut).timeIntervalSince(now), 5400, accuracy: 1)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }
}
