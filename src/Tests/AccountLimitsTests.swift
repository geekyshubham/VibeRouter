import SwiftUI
import XCTest
@testable import CLIProxyMenuBar

final class AccountLimitsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func account(_ id: String, type: ServiceType = .codex, disabled: Bool = false, expired: Date? = nil) -> AuthAccount {
        AuthAccount(id: id, email: "\(id)@example.com", login: nil, type: type, expired: expired,
                    filePath: URL(fileURLWithPath: "/nonexistent/\(id)"), isDisabled: disabled)
    }

    private func window(_ used: Double, minutes: Int = 300, hours: Double = 2, label: String? = nil) -> RateWindow {
        RateWindow(usedPercent: used, windowMinutes: minutes, resetsAt: now.addingTimeInterval(hours * 3600), label: label)
    }

    private func row(_ id: String, _ windows: [RateWindow] = [], type: ServiceType = .codex, error: String? = nil,
                     signIn: String? = nil, disabled: Bool = false, provider: String = "codex") -> AccountLimits {
        AccountLimits(account: account(id, type: type, disabled: disabled),
                      usage: ProviderUsageSnapshot(id: id, providerID: provider, windows: windows, updatedAt: now, errorMessage: error,
                                                   isStale: error != nil && !windows.isEmpty),
                      signInReason: signIn, now: now)
    }

    func testAFailingAccountIsNeverGreen() {
        let failing: [AccountLimits] = [
            row("a", error: "Could not load limits"),
            row("b", [window(5)], error: "No connection"),
            row("c", [window(5)], signIn: "Signed out"),
            row("d", [window(5)], disabled: true),
            AccountLimits(account: account("e", expired: Date(timeIntervalSince1970: 0)), usage: nil, now: now),
        ]
        for row in failing {
            XCTAssertNotEqual(row.condition.dotColor(used: row.used), MenuBarDesign.success, "\(row.id) is shown as healthy")
            XCTAssertNotEqual(row.condition.spokenStatus, "Working")
        }
        XCTAssertEqual(row("f", [window(5)]).condition.dotColor(used: 5), MenuBarDesign.success)
    }

    func testStaleAccountsKeepTheirNumbers() {
        let stale = row("a", [window(40)], error: "No connection")
        XCTAssertTrue(stale.isStale)
        XCTAssertEqual(stale.used, 40)
        XCTAssertEqual(stale.mostUrgent?.usedPercent, 40)
    }

    func testMostUrgentFirstAndSignInsOnTop() {
        let rows = AccountLimits.sorted([
            row("low", [window(10)]), row("off", [window(99)], disabled: true), row("failed", error: "x"),
            row("high", [window(20), window(91)]), row("signIn", [window(1)], signIn: "Signed out"),
        ])
        XCTAssertEqual(rows.map(\.id), ["signIn", "high", "low", "failed", "off"])
    }

    func testALimitPastItsResetIsEmpty() {
        let past = window(97, hours: -1)
        XCTAssertEqual(past.used(at: now), 0)
        XCTAssertEqual(past.resetText(now: now), "Has reset since the last update")
        XCTAssertEqual(past.amountText(now: now), "0% used · 100% left")
    }

    func testWindowTitles() {
        XCTAssertEqual(window(1, minutes: 300).title(), "5-hour")
        XCTAssertEqual(window(1, minutes: 10_080).title(), "Weekly")
        XCTAssertEqual(window(1, minutes: 43_200).title(), "Monthly")
        XCTAssertEqual(window(1, label: "Gemini weekly").title(), "Gemini weekly")
    }

    func testFreshnessSpeaksForTheOldestRow() {
        XCTAssertEqual(Freshness.age(now.addingTimeInterval(-30), now: now), "just now")
        XCTAssertEqual(Freshness.age(now.addingTimeInterval(-150), now: now), "2 min ago")
        XCTAssertEqual(Freshness.age(now.addingTimeInterval(-7300), now: now), "2 hours ago")
        let old = AccountLimits(account: account("b"), usage: ProviderUsageSnapshot(
            id: "b", providerID: "codex", windows: [window(1)], updatedAt: now.addingTimeInterval(-600)), now: now)
        XCTAssertEqual(Freshness.oldest([row("a", [window(1)]), old]), now.addingTimeInterval(-600))
    }

    func testProviderOrderAndHiding() {
        let groups: [(type: ServiceType, rows: [AccountLimits])] = [
            (.claude, [row("c", [window(10)], type: .claude)]),
            (.codex, [row("x", [window(80)])]),
            (.gemini, [row("g", [window(50)], type: .gemini)]),
            (.kimi, []),
        ]
        XCTAssertEqual(ProviderOrder.arrange(groups, order: [], hidden: []).map(\.type), [.codex, .gemini, .claude])
        XCTAssertEqual(ProviderOrder.arrange(groups, order: ["gemini", "claude"], hidden: []).map(\.type), [.gemini, .claude, .codex])
        XCTAssertEqual(ProviderOrder.arrange(groups, order: [], hidden: ["codex"]).map(\.type), [.gemini, .claude])
    }

    // MARK: - Forecast

    func testForecastAgreesWithOverview() throws {
        let rows = [row("a", [window(91), window(48, minutes: 10_080, hours: 100)]), row("b", [window(11), window(20, minutes: 10_080, hours: 140)])]
        let short = try XCTUnwrap(LimitPool.make(rows, short: true))
        XCTAssertEqual(short.percentLeft, 49)
        XCTAssertEqual(short.title, "5-hour")
        let long = try XCTUnwrap(LimitPool.make(rows, short: false))
        XCTAssertEqual(long.percentLeft, 66)
        let reset = try XCTUnwrap(long.nextReset(now: now))
        XCTAssertEqual(reset.at, now.addingTimeInterval(100 * 3600))
        XCTAssertEqual(reset.gain, 24)
    }

    func testForecastKeepsStaleAccountsAndLeavesOutSignedOutOnes() {
        let rows = [row("a", [window(40)], error: "No connection"), row("b", [window(10)], signIn: "Signed out")]
        XCTAssertEqual(LimitPool.make(rows, short: true)?.accounts.count, 1)
        XCTAssertNil(LimitPool.make(rows, short: false))
    }

    func testForecastSentences() {
        XCTAssertEqual(LimitPool.outlookText(burn: nil, emptyAt: nil, days: 3, accounts: 1, now: now), "The forecast starts after about 10 minutes of readings.")
        XCTAssertEqual(LimitPool.outlookText(burn: 0, emptyAt: nil, days: 3, accounts: 1, now: now), "Nothing was used in the last 6 hours.")
        XCTAssertEqual(LimitPool.outlookText(burn: 2, emptyAt: nil, days: 3, accounts: 2, now: now), "At the pace of the last 6 hours, this lasts at least 3 days.")
        XCTAssertTrue(LimitPool.outlookText(burn: 2, emptyAt: now.addingTimeInterval(60), days: 3, accounts: 2, now: now).contains("both accounts run out about"))
    }

    // MARK: - Menu bar

    func testMenuBarFollowsTheMostUrgentAccount() {
        let rows = [row("a", [window(10)]), row("b", [window(62.4, hours: 2.2)]), row("c", error: "x")]
        XCTAssertEqual(MenuBarStatus.make(style: .icon, accountID: "", rows: rows, now: now).text, "")
        XCTAssertEqual(MenuBarStatus.make(style: .percent, accountID: "", rows: rows, now: now).text, "62%")
        let full = MenuBarStatus.make(style: .percentAndReset, accountID: "", rows: rows, now: now)
        XCTAssertEqual(full.text, "62% · 2h 12m")
        XCTAssertEqual(full.detail, "Codex, b@example.com: 62% used of 5-hour, resets in 2h 12m")
    }

    func testMenuBarFollowsAChosenAccount() {
        let rows = [row("a", [window(10)]), row("b", [window(62)]), row("c", signIn: "Signed out")]
        XCTAssertEqual(MenuBarStatus.make(style: .percent, accountID: "a", rows: rows, now: now).text, "10%")
        XCTAssertEqual(MenuBarStatus.make(style: .percent, accountID: "c", rows: rows, now: now).text, "–")
        XCTAssertEqual(MenuBarStatus.make(style: .percent, accountID: "removed", rows: rows, now: now).text, "62%")
        XCTAssertEqual(MenuBarStatus.make(style: .percent, accountID: "", rows: [], now: now).text, "–")
    }

    func testShortCountdown() {
        XCTAssertEqual(MenuBarStatus.shortCountdown(10), "1m")
        XCTAssertEqual(MenuBarStatus.shortCountdown(7_200), "2h")
        XCTAssertEqual(MenuBarStatus.shortCountdown(3 * 86_400 + 4 * 3_600 + 60), "3d 4h")
    }
}
