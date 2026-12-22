import XCTest
@testable import CLIProxyMenuBar

/// A percentage a provider stops sending is unknown. It must not become 0% or 100%.
final class UsageLimitParsingTests: XCTestCase {
    private func snapshot(_ windows: [RateWindow], provider: String = "claude", groups: [ProviderUsageSubAccount] = []) -> ProviderUsageSnapshot {
        ProviderUsageSnapshot(id: "a", providerID: provider, windows: windows, subAccounts: groups, updatedAt: Date())
    }

    func testUnreadableLimitIsNamedAndNeverShown() {
        let result = snapshot([.unreadable(label: "Weekly"), RateWindow(usedPercent: 40, label: "5-hour")])
        XCTAssertEqual(result.windows.map(\.displayTitle), ["5-hour"])
        XCTAssertEqual(result.headlineUsedPercent(), 40)
        XCTAssertTrue(result.lastError?.contains("Weekly") == true)
        XCTAssertNil(snapshot([.unreadable(label: "Weekly")]).headlineUsedPercent())
    }

    func testMissingPercentageIsUnknownForEveryProvider() {
        let claude = NativeUsageFetcher.claudeWindows(from: ["five_hour": ["resets_at": "2030-01-01T00:00:00Z"]])
        XCTAssertTrue(claude.first?.isUnreadable == true)

        let zai = NativeUsageFetcher.mapZaiQuotaLimits([["type": "TOKENS_LIMIT", "unit": 6, "used": 10]])
        XCTAssertTrue(zai.first?.isUnreadable == true)

        let copilot = NativeUsageFetcher.mapCopilotQuota(["entitlement": 300], resetsAt: nil, label: "Premium")
        XCTAssertTrue(copilot?.isUnreadable == true, "A missing figure used to read as 100% used")

        let openCode = NativeUsageFetcher.openCodeGoWindows(from: ["weekly": ["status": "ok"]])
        XCTAssertTrue(openCode.first?.isUnreadable == true)

        XCTAssertNil(NativeUsageFetcher.cloudCodeUsedPercent(remainingFraction: nil))
        let group = NativeUsageFetcher.cloudCodeQuotaGroups(from: [
            "groups": [["displayName": "Claude and GPT", "buckets": [["bucketId": "3p-weekly", "displayName": "Weekly Limit"]]]],
        ])
        let antigravity = snapshot(group.flatMap(\.windows), provider: "antigravity", groups: group)
        XCTAssertTrue(antigravity.windows.isEmpty)
        XCTAssertTrue(antigravity.subAccounts.allSatisfy { $0.windows.isEmpty })
        XCTAssertNil(antigravity.headlineUsedPercent())

        let kiro = NativeUsageFetcher.parseKiroLimits(["usageBreakdownList": [["resourceType": "CREDIT", "usageLimit": 1000]]])
        XCTAssertTrue(kiro.windows.first?.isUnreadable == true)

        let labs = NativeUsageFetcher.experientialLabsWindows(credits: ["total_credits": 20], key: nil)
        XCTAssertTrue(labs.first?.isUnreadable == true)

        let cursor = CursorQuotaParser.windows(from: ["individualUsage": ["plan": ["renamed": 4]]])
        XCTAssertTrue(cursor.first?.isUnreadable == true)
    }

    func testAntigravityReadsOnlyTheLiveHost() {
        XCTAssertTrue(NativeUsageFetcher.cloudCodeBaseURL.contains("daily-"))
    }

    func testClaudeModelLimitsComeFromTheLimitsArray() throws {
        let windows = NativeUsageFetcher.claudeWindows(from: [
            "five_hour": ["utilization": 12, "resets_at": "2030-01-01T05:00:00Z"],
            "seven_day": ["utilization": 40, "resets_at": "2030-01-05T00:00:00Z"],
            "limits": [
                ["kind": "session", "group": "session", "percent": 12],
                ["kind": "weekly_all", "group": "weekly", "percent": 40],
                ["kind": "weekly_scoped", "group": "weekly", "percent": 100, "resets_at": "2030-01-05T00:00:00Z",
                 "scope": ["model": ["display_name": "Fable"]]],
                ["kind": "weekly_scoped", "group": "weekly", "scope": ["model": ["display_name": "Next"]]],
            ],
        ])
        XCTAssertEqual(windows.map(\.displayTitle), ["5-hour", "Weekly", "Weekly (Fable)", "Weekly (Next)"])
        let fable = windows[2]
        XCTAssertEqual(fable.usedPercent, 100)
        XCTAssertEqual(fable.windowMinutes, 10_080)
        XCTAssertNotNil(fable.resetsAt)
        XCTAssertTrue(windows[3].isUnreadable)
        XCTAssertEqual(snapshot(windows).headlineUsedPercent(at: Date(timeIntervalSince1970: 1_800_000_000)), 100)
    }

    func testClaudeWithoutTheLimitsArrayStillWorks() {
        XCTAssertEqual(NativeUsageFetcher.claudeWindows(from: ["seven_day": ["utilization": 7]]).map(\.usedPercent), [7])
        XCTAssertTrue(NativeUsageFetcher.claudeWindows(from: [:]).isEmpty)
    }

    func testExtraUsageCreditsAreShownButDoNotSetTheHeadline() throws {
        let windows = NativeUsageFetcher.claudeWindows(from: [
            "five_hour": ["utilization": 5],
            "extra_usage": ["is_enabled": true, "monthly_limit": 2000, "used_credits": 2000],
        ])
        let extra = try XCTUnwrap(windows.last)
        XCTAssertEqual(extra.totalValue, 20)
        XCTAssertEqual(extra.remainingValue, 0)
        XCTAssertEqual(snapshot(windows).headlineUsedPercent(), 5)
        XCTAssertEqual(snapshot(windows).mostUrgentWindow()?.displayTitle, "5-hour")
        XCTAssertEqual(NativeUsageFetcher.claudeWindows(from: ["extra_usage": ["is_enabled": false, "monthly_limit": 1]]).count, 0)
    }

    func testCountdownIsWorkedOutWhenShown() throws {
        let checked = Date(timeIntervalSince1970: 1_800_000_000)
        let window = RateWindow(usedPercent: 93, resetsAt: checked.addingTimeInterval(3 * 3600), resetDescription: "Resets in 3h")
        XCTAssertTrue(window.resetText(at: checked)?.contains("in 3h") == true)
        XCTAssertTrue(window.resetText(at: checked.addingTimeInterval(3600))?.contains("in 2h") == true)
        let later = checked.addingTimeInterval(5 * 3600)
        XCTAssertEqual(window.resetText(at: later), "Reset since the last check")
        XCTAssertEqual(window.usedPercent(at: later), 0)
        let restored = try JSONDecoder().decode(RateWindow.self, from: JSONEncoder().encode(window))
        XCTAssertTrue(restored.resetText(at: checked.addingTimeInterval(3600))?.contains("in 2h") == true)
        XCTAssertEqual(RateWindow(usedPercent: 1, resetDescription: "Spent $1 today").resetText(), "Spent $1 today")
    }

    func testMostUrgentWindowPrefersTheFullestAndLongestBlock() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let session = RateWindow(usedPercent: 100, resetsAt: now.addingTimeInterval(3600), label: "5-hour")
        let weekly = RateWindow(usedPercent: 100, resetsAt: now.addingTimeInterval(86_400), label: "Weekly")
        let over = RateWindow(usedPercent: 100, resetsAt: now.addingTimeInterval(-60), label: "Old")
        XCTAssertEqual(snapshot([session, weekly, over]).mostUrgentWindow(at: now)?.label, "Weekly")
        XCTAssertNil(snapshot([]).mostUrgentWindow(at: now))
    }

    func testABarelyUsedCursorPlanIsNotReadAsAFraction() {
        let plan: [String: Any] = ["totalPercentUsed": 0.8, "breakdown": ["included": 2000, "bonus": 0, "total": 2000]]
        XCTAssertEqual(CursorQuotaParser.usedPercent(from: plan, percentKeys: ["totalPercentUsed"]), 0.8)
    }
}
