import XCTest
@testable import CLIProxyMenuBar

final class UsageAlertTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let rules = UsageAlertEngine.Rules()

    private func account(_ id: String = "codex-sam.json", disabled: Bool = false) -> AuthAccount {
        AuthAccount(id: id, email: "sam@example.com", login: nil, type: .codex, expired: nil,
                    filePath: URL(fileURLWithPath: "/nonexistent/\(id)"), isDisabled: disabled)
    }

    private func row(_ used: Double, resetsIn hours: Double = 2, at time: Date? = nil, error: String? = nil, signIn: String? = nil) -> AccountLimits {
        let time = time ?? now
        let window = RateWindow(usedPercent: used, windowMinutes: 300, resetsAt: time.addingTimeInterval(hours * 3600), label: "5-hour")
        return AccountLimits(
            account: account(),
            usage: ProviderUsageSnapshot(id: "codex-sam.json", providerID: "codex", windows: [window], updatedAt: time, errorMessage: error, isStale: error != nil),
            signInReason: signIn, now: time
        )
    }

    func testEachThresholdIsSentOncePerReset() {
        var memory = UsageAlertEngine.Memory()
        var sent: [UsageAlert.Kind] = []
        for used in [79.0, 80, 85, 94, 95, 97, 100, 100] {
            let result = UsageAlertEngine.evaluate(rows: [row(used)], rules: rules, memory: memory, now: now)
            memory = result.memory
            sent += result.alerts.map(\.kind)
        }
        XCTAssertEqual(sent, [.nearlyOut, .nearlyOut])
    }

    func testAJumpPastBothThresholdsIsOneAlert() {
        let first = UsageAlertEngine.evaluate(rows: [row(99)], rules: rules, memory: .init(), now: now)
        XCTAssertEqual(first.alerts.count, 1)
        // Dropping back under the second threshold must not make the first one news again.
        let second = UsageAlertEngine.evaluate(rows: [row(90)], rules: rules, memory: first.memory, now: now)
        XCTAssertEqual(second.alerts, [])
    }

    func testAResetTimeThatDriftsBySecondsDoesNotRepeatTheAlert() {
        var memory = UsageAlertEngine.Memory()
        var count = 0
        for drift in [0.0, 30, -20, 45] {
            let result = UsageAlertEngine.evaluate(rows: [row(85, resetsIn: 2 + drift / 3600)], rules: rules, memory: memory, now: now)
            memory = result.memory
            count += result.alerts.count
        }
        XCTAssertEqual(count, 1)
    }

    func testResetIsSaidOnceAndOnlyAfterAWarning() {
        let quiet = UsageAlertEngine.evaluate(rows: [row(50)], rules: rules, memory: .init(), now: now)
        let later = now.addingTimeInterval(3 * 3600)
        XCTAssertEqual(UsageAlertEngine.evaluate(rows: [row(0, at: later)], rules: rules, memory: quiet.memory, now: later).alerts, [])

        let warned = UsageAlertEngine.evaluate(rows: [row(96)], rules: rules, memory: .init(), now: now)
        let reset = UsageAlertEngine.evaluate(rows: [row(1, at: later)], rules: rules, memory: warned.memory, now: later)
        XCTAssertEqual(reset.alerts.map(\.kind), [.limitReset])
        XCTAssertEqual(UsageAlertEngine.evaluate(rows: [row(1, at: later)], rules: rules, memory: reset.memory, now: later).alerts, [])
        // The new period warns again.
        XCTAssertEqual(UsageAlertEngine.evaluate(rows: [row(82, at: later)], rules: rules, memory: reset.memory, now: later).alerts.map(\.kind), [.nearlyOut])
    }

    func testOldNumbersNeverWarn() {
        let result = UsageAlertEngine.evaluate(rows: [row(99, error: "No connection")], rules: rules, memory: .init(), now: now)
        XCTAssertEqual(result.alerts, [])
    }

    func testSignInIsSaidOnceUntilItIsFixed() {
        let broken = row(10, signIn: "ChatGPT ended this sign-in.")
        let first = UsageAlertEngine.evaluate(rows: [broken], rules: rules, memory: .init(), now: now)
        XCTAssertEqual(first.alerts.map(\.kind), [.needsSignIn])
        let second = UsageAlertEngine.evaluate(rows: [broken], rules: rules, memory: first.memory, now: now)
        XCTAssertEqual(second.alerts, [])
        let fixed = UsageAlertEngine.evaluate(rows: [row(10)], rules: rules, memory: second.memory, now: now)
        XCTAssertEqual(UsageAlertEngine.evaluate(rows: [broken], rules: rules, memory: fixed.memory, now: now).alerts.map(\.kind), [.needsSignIn])
    }

    func testTurnedOffKindsStaySilentAndDoNotFireLater() {
        var silent = rules
        silent.nearlyOut = false
        let result = UsageAlertEngine.evaluate(rows: [row(90)], rules: silent, memory: .init(), now: now)
        XCTAssertEqual(result.alerts, [])
        XCTAssertEqual(UsageAlertEngine.evaluate(rows: [row(91)], rules: rules, memory: result.memory, now: now).alerts, [])
    }

    func testMemorySurvivesARestart() async throws {
        let suite = "alert-tests-\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let rows = [row(90)]
        let now = now
        let count = await MainActor.run { () -> [Int] in
            let settings = AppSettings(defaults: store)
            var sent = 0
            let center = { UsageAlertCenter(settings: settings, store: store, rows: { rows }, send: { _ in sent += 1 }) }
            center().check(now: now)
            let whileOff = sent
            settings.alertsEnabled = true
            center().check(now: now)
            center().check(now: now)
            return [whileOff, sent]
        }
        XCTAssertEqual(count, [0, 1])
    }
}
