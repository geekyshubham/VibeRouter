import XCTest
@testable import CLIProxyMenuBar

final class UsageStoreTests: XCTestCase {
    private func account(_ id: String, disabled: Bool = false) -> AuthAccount {
        AuthAccount(id: id, email: "\(id)@example.com", login: nil, type: .zai, expired: nil,
                    filePath: URL(fileURLWithPath: "/nonexistent/\(id)"), isDisabled: disabled)
    }

    private static func full(_ id: String) -> ProviderUsageSnapshot {
        ProviderUsageSnapshot(id: id, providerID: "zai", windows: [RateWindow(usedPercent: 100, label: "Weekly")], updatedAt: Date())
    }

    func testRemovedAndDisabledAccountsStopCountingAtOnce() async {
        let store = UsageStore(fetchUsage: { _, account in Self.full(account.id) }, scanCosts: { _ in ([], []) }, recordHistory: { _ in })
        var accounts = [account("a.json"), account("b.json")]
        store.configure { [.zai: accounts] }
        await store.refreshVisibleProviders(from: [.zai], accounts: [.zai: accounts])
        XCTAssertEqual(store.usageByAccountID.count, 2)

        accounts = [account("a.json", disabled: true)]
        XCTAssertTrue(store.usageByAccountID.isEmpty, "No sweep has run since, and none may be needed")
        XCTAssertTrue(store.allSnapshots.isEmpty)
        XCTAssertNil(store.snapshot(for: accounts[0]))
    }

    /// The scan is slower than the refresh interval on a Mac with a lot of history.
    func testRefreshDoesNotDiscardOrRepeatARunningScan() async {
        let gate = ScanGate()
        let cost = ProviderCostSnapshot.make(providerID: "claude", sessionTokens: 1, sessionCostUSD: 0, last30DaysTokens: 7, last30DaysCostUSD: 0)
        let store = UsageStore(fetchUsage: { _, account in Self.full(account.id) }, scanCosts: { _ in
            await gate.run()
            return ([cost], [])
        }, recordHistory: { _ in })
        let accounts = [account("a.json")]
        store.configure { [.zai: accounts] }
        for _ in 0..<3 { await store.refreshVisibleProviders(from: [.zai], accounts: [.zai: accounts]) }
        XCTAssertFalse(store.isRefreshing, "Limits are ready before the scan is")
        await gate.open()
        await store.waitForCostScan()
        let runs = await gate.runs
        XCTAssertEqual(runs, 1)
        XCTAssertEqual(store.costByProvider["claude"]?.last30DaysTokens, 7)
    }
}

private actor ScanGate {
    private(set) var runs = 0
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run() async {
        runs += 1
        if !isOpen { await withCheckedContinuation { waiters.append($0) } }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
