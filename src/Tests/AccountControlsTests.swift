import XCTest
@testable import CLIProxyMenuBar

/// Signing in, switching, naming and the settings they use.
final class AccountControlsTests: XCTestCase {
    private func account(_ id: String, type: ServiceType = .codex) -> AuthAccount {
        AuthAccount(id: id, email: "sam@example.com", login: nil, type: type, expired: nil,
                    filePath: URL(fileURLWithPath: "/nonexistent/\(id)"), isDisabled: false)
    }

    private func settings() throws -> (AppSettings, UserDefaults, String) {
        let suite = "account-controls-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (AppSettings(defaults: defaults), defaults, suite)
    }

    // MARK: - Signing in

    @MainActor func testACancelledSignInShowsNoFailureWhenItsProcessEnds() async {
        let actions = AccountActions()
        var finish: ((Bool, String) -> Void)?
        var cancelled = 0
        actions.configure(runAuth: { _, _, _, done in finish = done }, cancelAuth: { cancelled += 1 })
        actions.signIn(.codex, command: .codexLogin)
        XCTAssertEqual(actions.signIns["codex"]?.canCancel, true)
        actions.cancelSignIn(.codex)
        XCTAssertEqual(cancelled, 1)
        XCTAssertNil(actions.signIns["codex"])
        finish?(false, "terminated")
        await settle()
        XCTAssertNil(actions.notices["codex"])
    }

    @MainActor func testEachProviderHasItsOwnStateAndANewSignInExplainsTheOldOne() async {
        let actions = AccountActions()
        var finish: [(Bool, String) -> Void] = []
        actions.configure(runAuth: { _, _, _, done in finish.append(done) }, cancelAuth: {})
        actions.signIn(.codex, command: .codexLogin)
        actions.signIn(.claude, command: .claudeLogin)
        XCTAssertNil(actions.signIns["codex"])
        XCTAssertEqual(actions.notices["codex"]?.isError, false)
        XCTAssertNotNil(actions.signIns["claude"])
        // The first process ends late. It must not touch the sign-in that is running now.
        finish[0](false, "terminated")
        await settle()
        XCTAssertNotNil(actions.signIns["claude"])
        XCTAssertEqual(actions.notices["codex"]?.isError, false)
        finish[1](true, "")
        await settle()
        XCTAssertEqual(actions.notices["claude"]?.text, "Signed in to Claude Code.")
    }

    func testSignInFailuresAreWrittenForPeople() async {
        let texts = await MainActor.run {
            [AccountActions.signInNotice(.codex, command: .codexLogin, success: false, output: "exit status 1: {\"error\":\"invalid_grant\"}"),
             AccountActions.signInNotice(.cursor, command: .cursorLogin, success: false, output: "no session")]
        }
        for notice in texts {
            XCTAssertTrue(notice.isError)
            XCTAssertFalse(notice.text.contains("exit status") || notice.text.contains("{"))
            XCTAssertNotNil(notice.details)
        }
    }

    func testKiroSignsInAgainTheWayTheAccountWasMade() async {
        let commands = await MainActor.run {
            [["provider": "Google"], ["provider": "github"], [:], ["start_url": KiroAWSAuth.builderIDStartURL],
             ["start_url": "https://company.example.com/start", "region": "eu-west-1"]].map(AccountActions.kiroCommand)
        }
        XCTAssertEqual(commands, [.kiroGoogleLogin, .kiroGitHubLogin, .kiroLogin, .kiroLogin,
                                  .kiroOrganizationLogin(startURL: "https://company.example.com/start", region: "eu-west-1")])
    }

    // MARK: - Switching

    @MainActor func testSwitchingAsksWheneverSomethingWouldClose() async {
        var performed: [String] = []
        func switcher(asks: Bool, closes: String?) -> AccountSwitcher {
            AccountSwitcher(impact: { _ in closes }, asksFirst: { asks },
                            perform: { performed.append($0.account.id); return .switched(message: "Switched.") })
        }
        let quick = switcher(asks: false, closes: nil)
        quick.request(account("a"))
        XCTAssertNil(quick.pending)
        await settle()
        XCTAssertEqual(performed, ["a"])

        let closing = switcher(asks: false, closes: "Codex will close.")
        closing.request(account("b"))
        await settle()
        XCTAssertEqual(performed, ["a"], "closing something needs a yes even when questions are off")
        XCTAssertEqual(closing.pending?.closes, "Codex will close.")
        if let request = closing.pending { closing.confirm(request) }
        await settle()
        XCTAssertEqual(performed, ["a", "b"])
        XCTAssertEqual(closing.notices["b"]?.text, "Switched.")
    }

    @MainActor func testASuggestionUsesTheSameQuestionAndRespectsNotNow() async {
        let switcher = AccountSwitcher(impact: { _ in "Antigravity will close." }, asksFirst: { false }, perform: { _ in .switched(message: "") })
        let now = Date()
        let lab = account("lab", type: .antigravity)
        XCTAssertTrue(switcher.suggest(lab, reason: "Nearly out", now: now))
        XCTAssertFalse(switcher.suggest(lab, reason: "Nearly out", now: now), "the same suggestion is not news twice")
        switcher.acceptSuggestion()
        XCTAssertEqual(switcher.pending?.account.id, "lab")
        switcher.turnDownSuggestion(now: now)
        XCTAssertNil(switcher.pending)
        XCTAssertFalse(switcher.suggest(lab, reason: "Nearly out", now: now.addingTimeInterval(3600)))
        XCTAssertNil(switcher.suggestion)
        XCTAssertTrue(switcher.suggest(lab, reason: "Nearly out", now: now.addingTimeInterval(6 * 3600)))
    }

    // MARK: - Names and privacy

    func testEmailsAreHiddenButStayDifferent() {
        XCTAssertEqual(Privacy.text("Switched to sam@example.com.", hidden: true), "Switched to sa•••@e•••.")
        XCTAssertEqual(Privacy.text("sam@example.com", hidden: false), "sam@example.com")
        XCTAssertNotEqual(Privacy.text("work@example.com", hidden: true), Privacy.text("sam@example.com", hidden: true))
    }

    func testNicknameWinsAndCanBeRemoved() throws {
        let (settings, defaults, suite) = try settings()
        defer { defaults.removePersistentDomain(forName: suite) }
        let sam = account("codex-sam.json")
        XCTAssertEqual(AccountName.text(for: sam, email: "other@example.com", settings: settings), "sam@example.com")
        AccountName.setNickname("  Work ", for: sam, settings: settings)
        XCTAssertEqual(AccountName.text(for: sam, settings: settings), "Work")
        XCTAssertEqual(AppSettings(defaults: defaults).accountNicknames, ["codex-sam.json": "Work"])
        AccountName.setNickname("", for: sam, settings: settings)
        settings.hideEmails = true
        XCTAssertEqual(AccountName.text(for: sam, settings: settings), "sa•••@e•••")
    }

    // MARK: - Settings

    func testTheOldBadgeBecomesAPercentage() throws {
        let (fresh, defaults, suite) = try settings()
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(fresh.menuBarStyle, .icon)
        XCTAssertFalse(fresh.hasChosenAlerts)
        XCTAssertFalse(fresh.alertsEnabled)
        defaults.set(true, forKey: "ultra.menuBarUsageBadge")
        let upgraded = AppSettings(defaults: defaults)
        XCTAssertEqual(upgraded.menuBarStyle, .percent)
        upgraded.menuBarStyle = .icon
        XCTAssertEqual(AppSettings(defaults: defaults).menuBarStyle, .icon, "the old badge must not come back")
    }

    func testRangeLabelIsTheRealSetting() throws {
        let (settings, defaults, suite) = try settings()
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(settings.historyLabel, "Last 30 days")
        settings.analyticsHistoryDays = 90
        XCTAssertEqual(settings.historyLabel, "Last 90 days")
    }

    // MARK: - Export

    func testCSVHasOneRowPerDayProviderAndModel() throws {
        let day = UsageDayKey(value: "2026-12-20")
        let model = DailyModelUsage(model: "=cmd,\"x\"", inputTokens: 10, outputTokens: 5, cacheReadTokens: 2, totalVolume: 17, estimatedCostUSD: 0.5, requestCount: 3, volumeUnit: .tokens)
        let credits = DailyModelUsage(model: "auto", inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, totalVolume: 1_500, estimatedCostUSD: 0.06, requestCount: 1, volumeUnit: .credits)
        let lines = UsageCSV.make([DailyUsageSummary(day: day, providers: [
            DailyProviderUsage(providerID: "claude", models: [model], volumeUnit: .tokens, fidelity: .exact),
            DailyProviderUsage(providerID: "kiro", models: [credits], volumeUnit: .credits, fidelity: .exact),
        ])]).components(separatedBy: "\r\n")
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(lines[0], UsageCSV.header)
        // A model name from a log file must not become a formula in a spreadsheet.
        XCTAssertEqual(lines[1], "2026-12-20,Claude Code,\"'=cmd,\"\"x\"\"\",10,5,2,0,17,tokens,3,0.5000,exact")
        XCTAssertEqual(lines[2], "2026-12-20,Kiro,auto,0,0,0,0,1.500,credits,1,0.0600,exact")
    }
}

/// Lets the tasks that callbacks start on the main actor finish.
@MainActor private func settle() async {
    for _ in 0..<20 { await Task.yield() }
    try? await Task.sleep(nanoseconds: 20_000_000)
}
